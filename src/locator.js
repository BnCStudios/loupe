// Finds elements and gets them ready, for locator.zig. Runs in a world of its own: it
// shares the document with the page, but none of the page's variables or changed built-ins.
// `node` is the one that is meant by a locator that has no selector.
(request, node) => {
  "use strict";
  const world = (globalThis.loupe ??= { target: null, named: null, before: null, guard: null });
  const FRAME_MS = 100;
  const STALLED_TRIES = 10;
  const PREVIEWS = 3;

  const normalize = (text) => text.replace(/\s+/g, " ").trim();
  const shorten = (text, max) => (text.length > max ? text.slice(0, max) + "..." : text);
  const isOneOf = (element, names) => names.split(" ").includes(element.localName);

  /// The parent as it is shown, out of slots and shadow roots.
  const parentOf = (element) => element.assignedSlot ?? element.parentElement ?? (element.parentNode instanceof ShadowRoot ? element.parentNode.host : null);
  /// The child nodes as they are shown.
  const childrenOf = (element) => {
    if (element.shadowRoot) return [...element.shadowRoot.childNodes];
    const assigned = element.localName === "slot" ? element.assignedNodes() : [];
    return assigned.length > 0 ? assigned : [...element.childNodes];
  };
  const someAbove = (element, test) => {
    for (let node = element; node; node = parentOf(node)) if (test(node)) return true;
    return false;
  };

  /// All elements, with those of open shadow roots right after their host.
  const everything = (root = document, out = []) => {
    for (const element of root.querySelectorAll("*")) {
      out.push(element);
      if (element.shadowRoot) everything(element.shadowRoot, out);
    }
    return out;
  };

  const describe = (element) => {
    const names = element.id ? ["id"] : ["data-testid", "name", "type", "role", "class"].filter((name) => element.getAttribute(name)).slice(0, 2);
    return `<${[element.localName, ...names.map((name) => `${name}="${shorten(element.getAttribute(name), 40)}"`)].join(" ")}>`;
  };
  const preview = (element) => {
    const text = shorten(normalize(isOneOf(element, "input select textarea") ? "" : element.textContent), 40);
    return describe(element) + (text && ` "${text}"`);
  };

  // What is shown.

  const isShown = (element) => {
    if (isOneOf(element, "option optgroup") && element.closest("select")) return !element.hidden && isShown(element.closest("select"));
    const style = getComputedStyle(element);
    if (style.display !== "contents") return element.checkVisibility({ visibilityProperty: true, checkVisibilityCSS: true });
    const parent = parentOf(element);
    return style.visibility === "visible" && (!parent || isShown(parent));
  };
  const rectsOf = (element) => [...element.getClientRects()].filter((rect) => rect.width > 0 && rect.height > 0);
  const isVisible = (element) => {
    if (!element.isConnected || !isShown(element)) return false;
    if (getComputedStyle(element).display !== "contents") return rectsOf(element).length > 0;
    return childrenOf(element).some((child) => {
      if (child instanceof Element) return isVisible(child);
      if (!(child instanceof Text)) return false;
      const range = document.createRange();
      range.selectNodeContents(child);
      return rectsOf(range).length > 0;
    });
  };
  const isExposed = (element) => isShown(element) && !someAbove(element, (node) => node.getAttribute("aria-hidden") === "true" || node.inert);

  // Roles, after "ARIA in HTML" and the HTML accessibility mappings.

  const ROLES = new Set(("alert alertdialog application article banner blockquote button caption cell checkbox code columnheader combobox comment complementary " +
    "contentinfo definition deletion dialog directory document emphasis feed figure form generic grid gridcell group heading img insertion link list listbox " +
    "listitem log main mark marquee math menu menubar menuitem menuitemcheckbox menuitemradio meter navigation none note option paragraph presentation " +
    "progressbar radio radiogroup region row rowgroup rowheader scrollbar search searchbox separator slider spinbutton status strong subscript suggestion " +
    "superscript switch tab table tablist tabpanel term textbox time timer toolbar tooltip tree treegrid treeitem").split(" "));
  const synonym = (role) => ({ image: "img", none: "presentation" })[role] ?? role;
  const isRole = (role) => ROLES.has(role) || role.startsWith("doc-") || role.startsWith("graphics-");

  const PLAIN_ROLES = {
    address: "group", article: "article", aside: "complementary", blockquote: "blockquote", button: "button", caption: "caption", code: "code",
    datalist: "listbox", dd: "definition", del: "deletion", details: "group", dfn: "term", dialog: "dialog", dt: "term", em: "emphasis", fieldset: "group",
    figure: "figure", form: "form", h1: "heading", h2: "heading", h3: "heading", h4: "heading", h5: "heading", h6: "heading", hr: "separator",
    html: "document", ins: "insertion", li: "listitem", main: "main", math: "math", menu: "list", meter: "meter", nav: "navigation", ol: "list",
    optgroup: "group", option: "option", output: "status", p: "paragraph", progress: "progressbar", search: "search", strong: "strong", sub: "subscript",
    sup: "superscript", table: "table", tbody: "rowgroup", textarea: "textbox", tfoot: "rowgroup", thead: "rowgroup", time: "time", tr: "row", ul: "list",
  };
  const INPUT_ROLES = {
    button: "button", checkbox: "checkbox", email: "textbox", image: "button", number: "spinbutton", radio: "radio", range: "slider", reset: "button",
    search: "searchbox", submit: "button", tel: "textbox", text: "textbox", url: "textbox",
  };
  const impliedRole = (element) => {
    switch (element.localName) {
      case "a":
      case "area":
        return element.hasAttribute("href") ? "link" : "generic";
      case "header":
      case "footer":
        if (someAbove(parentOf(element), (node) => isOneOf(node, "article aside main nav section"))) return "generic";
        return element.localName === "header" ? "banner" : "contentinfo";
      case "img":
        return element.getAttribute("alt") === "" && !element.title && !element.getAttribute("aria-label") ? "presentation" : "img";
      case "input": {
        const role = INPUT_ROLES[element.type];
        return element.hasAttribute("list") && (role === "textbox" || role === "searchbox") ? "combobox" : role;
      }
      case "section":
        return nameOf(element, "region") ? "region" : "generic";
      case "select":
        return element.multiple || element.size > 1 ? "listbox" : "combobox";
      case "td":
        return element.closest("table")?.matches("[role=grid], [role=treegrid]") ? "gridcell" : "cell";
      case "th":
        return /^row/.test(element.scope) ? "rowheader" : "columnheader";
    }
    return PLAIN_ROLES[element.localName];
  };
  const roleOf = (element) => {
    const given = (element.getAttribute("role") ?? "").toLowerCase().split(/\s+/).find(isRole);
    // What can take the focus cannot be declared to be nothing.
    if (!given || (synonym(given) === "presentation" && element.tabIndex >= 0)) return impliedRole(element);
    return synonym(given);
  };

  // Names, after "Accessible Name and Description Computation".

  const NAMED_BY_CONTENT = new Set("button cell checkbox columnheader gridcell heading link menuitem menuitemcheckbox menuitemradio option radio row rowheader switch tab tooltip treeitem".split(" "));
  const BUTTON_TYPES = ["button", "submit", "reset"];
  const buttonText = (element) => element.getAttribute("value") ?? { submit: "Submit", reset: "Reset" }[element.type] ?? "";

  /// The text of a node as a part of some name. `skipped` is the control that a label is for.
  const contentOf = (node, skipped, hasHidden) => {
    if (node instanceof Text) return node.data;
    if (!(node instanceof Element) || node === skipped || isOneOf(node, "script style template noscript")) return "";
    if (!hasHidden && (node.getAttribute("aria-hidden") === "true" || !isShown(node))) return "";
    const label = normalize(node.getAttribute("aria-label") ?? "");
    if (label) return label;
    if (isOneOf(node, "img area")) return node.alt || node.title;
    if (node.localName === "br") return " ";
    if (node.localName === "input") return BUTTON_TYPES.includes(node.type) ? buttonText(node) : ["checkbox", "radio", "password", "hidden", "file"].includes(node.type) ? "" : node.value;
    if (node.localName === "textarea") return node.value;
    if (node.localName === "select") return [...node.selectedOptions].map((option) => option.label).join(" ");
    const text = childrenOf(node).map((child) => contentOf(child, skipped, hasHidden)).join("");
    return /^(inline|contents)/.test(getComputedStyle(node).display) ? text : ` ${text} `;
  };
  const textOf = (element, skipped = null) => normalize(contentOf(element, skipped, !isShown(element)));
  const referredName = (element) => {
    const root = element.getRootNode();
    const ids = (element.getAttribute("aria-labelledby") ?? "").split(/\s+/).filter(Boolean);
    return normalize(ids.map((id) => root.getElementById?.(id)).filter(Boolean).map((part) => textOf(part)).join(" "));
  };
  const nativeName = (element) => {
    if (element.labels?.length > 0) return normalize([...element.labels].map((label) => textOf(label, element)).join(" "));
    if (isOneOf(element, "img area")) return element.alt;
    if (element.localName === "input") return BUTTON_TYPES.includes(element.type) ? buttonText(element) : element.type === "image" ? element.alt : "";
    const part = { fieldset: "legend", table: "caption", figure: "figcaption", svg: "title" }[element.localName];
    const own = part && [...element.children].find((child) => child.localName === part);
    return own ? textOf(own) : "";
  };
  const nameOf = (element, role) =>
    referredName(element) ||
    normalize(element.getAttribute("aria-label") ?? "") ||
    normalize(nativeName(element)) ||
    (NAMED_BY_CONTENT.has(role) && !isOneOf(element, "input select textarea") && normalize(childrenOf(element).map((child) => contentOf(child, null, false)).join(""))) ||
    normalize(element.getAttribute("title") ?? "") ||
    normalize(element.getAttribute("placeholder") ?? "");

  // Finding.

  const matcher = (wanted, isExact) => {
    const needle = isExact ? normalize(wanted) : normalize(wanted).toLowerCase();
    return isExact ? (text) => text === needle : (text) => text.toLowerCase().includes(needle);
  };

  const findCss = (css) => {
    const roots = [document];
    const all = everything();
    for (const element of all) if (element.shadowRoot) roots.push(element.shadowRoot);
    const found = new Set(roots.flatMap((root) => [...root.querySelectorAll(css)]));
    return roots.length === 1 ? [...found] : all.filter((element) => found.has(element));
  };

  const findRole = ({ role, name, exact }) => {
    const wanted = synonym(role);
    const isNamed = name == null ? () => true : matcher(name, exact);
    return everything().filter((element) => roleOf(element) === wanted && isExposed(element) && isNamed(nameOf(element, wanted)));
  };

  /// Leaves out what is not shown as text of the page: options and what a text area starts with.
  const findText = ({ text, exact }) => {
    const texts = new Map();
    const read = (node) => {
      if (node instanceof Text) return node.data;
      if (!(node instanceof Element) || isOneOf(node, "head script style template noscript select textarea")) return "";
      const own = node.localName === "input" ? (BUTTON_TYPES.includes(node.type) ? buttonText(node) : "") : childrenOf(node).map(read).join("");
      texts.set(node, normalize(own));
      return own;
    };
    const root = document.body ?? document.documentElement;
    read(root);
    const isMatch = matcher(text, exact);
    const isWithin = (own) => own.includes(normalize(text));
    const out = [];
    const visit = (element) => {
      const own = texts.get(element);
      // An element has all the text of those in it.
      if (own === undefined || !(exact ? isWithin(own) : isMatch(own))) return false;
      let isInner = false;
      for (const child of childrenOf(element)) if (child instanceof Element && visit(child)) isInner = true;
      if (isInner || !isMatch(own)) return isInner;
      out.push(element);
      return true;
    };
    visit(root);
    return out;
  };

  const CONTROLS = "button, input:not([type=hidden]), meter, output, progress, select, textarea, [contenteditable]:not([contenteditable=false]), " +
    "checkbox combobox listbox menuitemcheckbox menuitemradio radio radiogroup searchbox slider spinbutton switch textbox".split(" ").map((role) => `[role=${role}]`).join(", ");
  const findLabel = ({ text, exact }) => {
    const isMatch = matcher(text, exact);
    return everything().filter((element) => {
      if (!element.matches(CONTROLS)) return false;
      const labels = [...(element.labels ?? [])].map((label) => textOf(label, element));
      return [...labels, normalize(element.getAttribute("aria-label") ?? ""), referredName(element)].some((label) => label && isMatch(label));
    });
  };

  const whyInvalid = ({ css, role, text, label }) => {
    if (role && !isRole(role.role) && synonym(role.role) === role.role) return `there is no role '${role.role}'`;
    const words = text ?? label;
    if (words && !normalize(words.text)) return "the text is empty";
    if (css !== undefined) {
      try {
        document.createDocumentFragment().querySelector(css);
      } catch {
        return "the selector is not valid";
      }
    }
    return null;
  };
  const findAll = ({ css, role, text, label, test_id }) => {
    if (node) return [node];
    if (css !== undefined) return findCss(css);
    if (role) return findRole(role);
    if (text) return findText(text);
    if (label) return findLabel(label);
    return everything().filter((element) => element.getAttribute("data-testid") === test_id);
  };
  /// The one element that is meant, or why there is none.
  const pick = () => {
    const invalid = whyInvalid(request.selector);
    if (invalid) return { status: "invalid", reason: invalid };
    const all = findAll(request.selector);
    if (request.index == null && all.length > 1) {
      const more = all.length > PREVIEWS ? ", ..." : "";
      return { status: "ambiguous", count: all.length, reason: all.slice(0, PREVIEWS).map(preview).join(", ") + more };
    }
    const element = all.at(request.index ?? 0);
    if (!element) return { status: "missing", count: all.length, reason: all.length > 0 ? `there are only ${all.length} matches` : "nothing matches" };
    return { status: "ok", count: all.length, element };
  };

  // Whether an element can be used.

  const isDisabled = (element) =>
    element.matches(":disabled") || Boolean(element.closest("button")?.disabled) || Boolean(element.localName === "label" && element.control?.disabled) ||
    someAbove(element, (node) => node.getAttribute("aria-disabled") === "true");
  const isReadOnly = (element) => Boolean(element.readOnly) || element.getAttribute("aria-readonly") === "true";
  const whyNotReady = (element) => {
    if (!element.isConnected) return "it was removed from the page";
    if (!isVisible(element)) return "it is not visible";
    if (isDisabled(element)) return "it is disabled";
    if (someAbove(element, (node) => node.inert)) return "it is inert";
    if (request.action === "fill" && isReadOnly(element)) return "it is read-only";
    return null;
  };

  const hitAt = (x, y) => {
    let hit = document.elementFromPoint(x, y);
    while (hit?.shadowRoot) {
      const inner = hit.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === hit) break;
      hit = inner;
    }
    return hit;
  };
  /// Whether a click on `hit` is one on `target`: on something in it, or on its label.
  const belongs = (hit, target) => {
    if (target.localName === "label" && target.control === hit) return true;
    let isOther = false;
    return someAbove(hit, (node) => {
      if (node === target || (!isOther && node.localName === "label" && node.control === target)) return true;
      isOther ||= node.matches("a[href], button, input, select, textarea");
      return false;
    });
  };
  /// Whether a click on `hit` does something to another element than `target`. Around both of
  /// them there can be a link, but a label only stands for its own control.
  const isStray = (hit, target) => {
    if (belongs(hit, target)) return false;
    const holds = (node) => someAbove(target, (own) => own === node);
    return someAbove(hit, (node) => {
      if (node.localName === "label") return Boolean(node.control) && (Boolean(target.labels) || !holds(node));
      return node.matches("a[href], area[href], button, input, select, summary, textarea") && !holds(node);
    });
  };
  /// Where to press, or why that is not possible.
  const aim = (element) => {
    const boxes = getComputedStyle(element).display === "contents" ? childrenOf(element).filter((child) => child instanceof Element) : [element];
    let reason = "it is outside of the view";
    for (const rect of boxes.flatMap(rectsOf)) {
      const left = Math.max(rect.left, 0), right = Math.min(rect.right, innerWidth);
      const top = Math.max(rect.top, 0), bottom = Math.min(rect.bottom, innerHeight);
      if (left >= right || top >= bottom) continue;
      const x = (left + right) / 2, y = (top + bottom) / 2;
      const hit = hitAt(x, y);
      if (hit && belongs(hit, element)) return { x, y, hit };
      if (hit) reason = `covered by ${describe(hit)}`;
    }
    return { reason };
  };

  /// Waits until the next animation frame is over, with all that the page does in it, and
  /// says whether there was one. They can stop in a tab that is not in front.
  const frame = () =>
    new Promise((done) => {
      const timer = setTimeout(done, FRAME_MS, false);
      requestAnimationFrame(() => {
        clearTimeout(timer);
        scheduler.postTask(() => done(true), { priority: "user-blocking" });
      });
    });
  const isStill = async (element, frames) => {
    const box = () => {
      const { x, y, width, height } = element.getBoundingClientRect();
      return [x, y, width, height].join();
    };
    const first = box();
    for (let count = 0; count < frames; count++) {
      const isShowing = await frame();
      if (box() !== first) return false;
      // An animation stands where it is for some frames before it runs, and as long as
      // there are none. If they never come, that is not waited for without end.
      const isUnsure = someAbove(element, (node) =>
        node.getAnimations().some(({ pending, playState }) => pending || (!isShowing && playState === "running")));
      if (isUnsure && (isShowing || request.attempt < STALLED_TRIES)) return false;
    }
    return true;
  };

  const checkedOf = (element) => {
    if (element.localName === "input") return ["checkbox", "radio"].includes(element.type) ? element.checked : null;
    return ["checkbox", "menuitemcheckbox", "menuitemradio", "radio", "switch"].includes(roleOf(element)) ? element.getAttribute("aria-checked") === "true" : null;
  };

  // Filling.

  const SET_TYPES = ["color", "date", "datetime-local", "month", "range", "time", "week"];
  const TYPED_TYPES = ["email", "number", "password", "search", "tel", "text", "url"];
  const isTyped = (element) => element.localName === "textarea" || (element.localName === "input" && TYPED_TYPES.includes(element.type));
  /// Whether it is a field with nothing in it. A number field says so too of a text that is no number.
  const isBlank = (element) => isTyped(element) && element.value === "" && !element.validity.badInput;
  const editingHost = (element) => {
    let host = element;
    while (host.parentElement?.isContentEditable) host = host.parentElement;
    return host;
  };
  /// The value that a control makes of `value`, or null if it does not take it.
  const accepted = (element, value) => {
    const copy = element.cloneNode();
    copy.value = value;
    if (value === "" && element.type !== "range" && element.type !== "color") return "";
    if (element.type === "color") return copy.value === value.toLowerCase() ? copy.value : null;
    if (element.type === "range") return value.trim() !== "" && Number(copy.value) === Number(value) ? copy.value : null;
    return copy.value === "" ? null : copy.value;
  };

  const whyWrong = (element) => {
    switch (request.action) {
      case "check":
      case "uncheck":
        if (checkedOf(element) === null) return "it cannot be checked";
        if (request.action === "uncheck" && /radio$/.test(roleOf(element)) && checkedOf(element)) return "a radio button is only turned off by another one";
        return null;
      case "fill":
        return isTyped(element) || element.isContentEditable || (element.localName === "input" && SET_TYPES.includes(element.type)) ? null : "it takes no text";
      case "select":
        return element.localName === "select" ? null : "it is not a <select>";
    }
    return null;
  };
  /// Null, or the answer for an element for which there is nothing to wait.
  const settle = (element) => {
    const wrong = whyWrong(element);
    if (wrong) return { status: "wrong", reason: `${describe(element)}: ${wrong}` };
    if (request.action === "check" && checkedOf(element)) return { status: "done" };
    if (request.action === "uncheck" && !checkedOf(element)) return { status: "done" };
    if (request.action === "fill" && element.localName === "input" && [...SET_TYPES, "number"].includes(element.type) && accepted(element, request.value) === null)
      return { status: "value", reason: `${describe(element)} does not take '${request.value}'` };
    if (request.action === "select" && !element.multiple && request.values.length !== 1) return { status: "value", reason: `${describe(element)} takes one option` };
    return null;
  };

  // The guard. Between a check and the press that follows it, the page can replace, move
  // or cover the element, or go to another document. So a listener that comes before those
  // of the page looks at where the press arrived, and stops it when that is wrong.

  const report = (state) => globalThis.loupeReport?.(JSON.stringify({ token: request.token, state }));
  const FRAMES = "iframe, frame, object, embed";
  const MOUSE_EVENTS = ["pointerdown", "mousedown", "pointerup", "mouseup", "click", "auxclick", "contextmenu"];
  const KEY_EVENTS = ["keydown", "beforeinput", "keypress", "input", "keyup"];
  const FIRST_EVENTS = ["pointerdown", "mousedown", "keydown", "beforeinput"];
  /// Those that a key can still cause after its `keydown`.
  const LATER_KEY_EVENTS = ["beforeinput", "keypress", "click"];
  /// Whether this is what the action is about, and not only a key that is held with it or
  /// one that is going to change a text.
  const isDeciding = (event) => {
    if (request.is_mouse) return true;
    return request.action === "fill" ? event.type === "beforeinput" : event.type === "keydown" && event.key === request.key;
  };

  /// A press on a frame is not seen from outside of it, so frames let the mouse
  /// through until the guard has looked. Only one whose own style insists on the mouse,
  /// or in a shadow root that is made in between, still takes it, and then `finish`
  /// finds that frame there.
  const shieldFrames = () => {
    const sheet = new CSSStyleSheet();
    sheet.replaceSync(`${FRAMES} { pointer-events: none !important }`);
    const roots = [document, ...everything().flatMap((element) => element.shadowRoot ?? [])];
    for (const root of roots) root.adoptedStyleSheets = [...root.adoptedStyleSheets, sheet];
    return () => {
      for (const root of roots) root.adoptedStyleSheets = root.adoptedStyleSheets.filter((own) => own !== sheet);
    };
  };

  const selectionIn = (element) => (element.getRootNode().getSelection ? element.getRootNode() : document).getSelection();
  /// Whether there is anything to be seen of the text in `range`. An editor may leave out the
  /// space between its blocks, but not one that is shown.
  const isWritten = (element, range) => {
    const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
    const part = document.createRange();
    for (let text = walker.nextNode(); text; text = walker.nextNode()) {
      if (!range.intersectsNode(text)) continue;
      const start = text === range.startContainer ? range.startOffset : 0;
      const end = text === range.endContainer ? range.endOffset : text.length;
      if (start >= end) continue;
      if (/[^ \t\r\n\f]/.test(text.data.slice(start, end))) return true;
      if (!/^(normal|nowrap)$/.test(getComputedStyle(text.parentElement ?? element).whiteSpace)) return true;
      part.setStart(text, start);
      part.setEnd(text, end);
      if (rectsOf(part).length > 0) return true;
    }
    return false;
  };
  /// Whether what is typed now replaces the text of `element`, and is not added to it or
  /// goes next to it in the same editor. An empty element has nothing that could stay.
  const isSelected = (element) => {
    const selection = selectionIn(element);
    if (selection.rangeCount === 0) return false;
    const range = selection.getRangeAt(0);
    if (!element.contains(range.commonAncestorContainer)) return false;
    const before = document.createRange();
    before.selectNodeContents(element);
    const after = before.cloneRange();
    before.setEnd(range.startContainer, range.startOffset);
    after.setStart(range.endContainer, range.endOffset);
    return !isWritten(element, before) && !isWritten(element, after);
  };

  const hasAll = (element, attributes) => (attributes ?? []).every(({ name, value }) => element.getAttribute(name) === (value ?? null));
  /// Whether the element is still what it was at the last look. `later` is an event that comes
  /// of a press which has arrived already.
  const isMeant = (element, meant, later = null) => {
    if (!meant) return true;
    if (!hasAll(element, meant.attributes) || (!later && !hasAll(element, meant.states))) return false;
    if (meant.checked === undefined) return true;
    // A click has already changed the box when it is told about it.
    const isTurned = later?.type === "click" && later.composedPath()[0] === element;
    if (isTurned && element.type === "radio") return true;
    return element.checked === (isTurned ? !meant.checked : meant.checked);
  };

  /// Whether what was found is `target` itself, or a label that is still in the page and for it.
  const isNamed = (target) => world.named === target || Boolean(world.named?.isConnected && world.named.control === target);

  const arm = (target, point) => {
    world.guard?.disarm();
    // A key can click as well.
    const types = request.is_mouse ? MOUSE_EVENTS : [...KEY_EVENTS, "click"];
    const unshield = point && !point.hit.matches(FRAMES) ? shieldFrames() : () => {};
    const isRight = (event) => {
      unshield();
      const hit = event.composedPath()[0];
      if (!target.isConnected || !(hit instanceof Element) || isDisabled(target) || !belongs(hit, target) || !isNamed(world.target)) return false;
      // The event is about the whole editor, whatever part of it is meant.
      if (request.action === "fill" && !isTyped(target) && !isSelected(world.target)) return false;
      if (!request.is_mouse) return true;
      const top = hitAt(event.clientX, event.clientY);
      return top !== null && belongs(top, target);
    };
    /// Whether the rest of a press that arrived would now do something else. The same element
    /// made anew is not the one node that was meant, but any other locator means it as well.
    const isWrong = (event) => {
      const hit = event.composedPath()[0];
      if (!(hit instanceof Element)) return false;
      if (request.is_mouse) {
        if (guard.is_node && (!target.isConnected || target.control !== guard.control || !isNamed(target))) return true;
        if (!target.isConnected) return false;
        return isStray(hit, target) || !isMeant(world.named, guard.meant, event);
      }
      if (request.action !== "press" || !LATER_KEY_EVENTS.includes(event.type)) return false;
      // Without any focus a key goes to the whole page, and Enter clicks on the button of a form.
      if (!target.isConnected) return guard.is_node && event.type !== "click" && hit !== document.body && hit !== document.documentElement;
      return belongs(hit, target) && ((guard.is_node && !isNamed(target)) || !isMeant(world.named, guard.meant, event));
    };
    // The text can still go to another part of an editor, for all of which there is one
    // event, so what counts is whether anything happened in the part that is meant.
    const changes = request.action === "fill" && !isTyped(target) ? new MutationObserver(() => (guard.has_change = true)) : null;
    changes?.observe(world.target, { childList: true, characterData: true, subtree: true });
    // What `hold` waits for: the element of a click rests while the mouse is on its way to it,
    // or the page has heard of its new selection. After a key, Chrome holds such events back
    // until the next frame, and a task with them, but not the commands that come to us. A field
    // without text does not wait for that: no selection in it could keep an old text, and the
    // guard stops what comes to anything else.
    let rest = true;
    if (request.is_mouse && request.attempt === 0) rest = isStill(target, 1);
    else if (request.action === "fill" && !isBlank(target)) rest = scheduler.postTask(() => true);
    const guard = {
      token: request.token,
      state: "armed",
      /// Only that of `next_guard.js` is in a document that came after the check.
      is_next: false,
      /// Whether it is about one node, and not about whatever a selector finds.
      is_node: node != null,
      /// What a label is for.
      control: target.control,
      meant: request.meant,
      has_click: false,
      has_input: false,
      has_change: false,
      point,
      rest,
      /// Whether what is meant took some input. An editor may have put another element in
      /// its place.
      hasTaken: () => (changes && world.target.isConnected ? guard.has_change || changes.takeRecords().length > 0 : guard.has_input),
      disarm: () => {
        changes?.disconnect();
        clearTimeout(timer);
        unshield();
        for (const type of types) removeEventListener(type, onEvent, true);
        if (world.guard === guard) world.guard = null;
      },
    };
    const onEvent = (event) => {
      if (!event.isTrusted) return;
      if (request.is_mouse && Math.hypot(event.clientX - point.x, event.clientY - point.y) > 1.5) return;
      if (guard.state === "armed" && FIRST_EVENTS.includes(event.type)) {
        const isGood = isRight(event) && isMeant(world.named, guard.meant);
        if (isGood && !isDeciding(event)) return;
        guard.state = isGood ? "hit" : "missed";
        report(guard.state);
        // What the page did before is not the work of this input.
        changes?.takeRecords();
        guard.has_change = false;
      } else if (guard.state === "hit") {
        if (isWrong(event)) report((guard.state = "cut"));
        else if (event.type === "input") guard.has_input = true;
        else if (event.type === "click") guard.has_click = true;
      }
      if (guard.state !== "missed" && guard.state !== "cut") return;
      event.stopImmediatePropagation();
      // Without this one there would be no `mousedown`, whose default is to move the focus.
      if (event.type !== "pointerdown") event.preventDefault();
    };
    const timer = setTimeout(guard.disarm, request.expires_ms);
    for (const type of types) addEventListener(type, onEvent, { capture: true, passive: false });
    world.guard = guard;
  };

  const CHANGED = "it changed right before the press";
  const CHANGING = "the page is changing";
  const MOVING = "it is moving";
  /// The last word before the press. What the element has to be like can be known only now.
  const hold = async () => {
    const { guard } = world;
    const isMine = () => world.guard === guard && guard?.token === request.token && !guard.is_next;
    if (!isMine()) return { status: "wait", reason: CHANGING };
    if (!(await guard.rest)) return { status: "wait", reason: MOVING };
    if (!isMine()) return { status: "wait", reason: CHANGING };
    if (request.is_mouse) {
      const reason = whyNotReady(world.target) ?? aim(world.target).reason;
      if (reason) return { status: "wait", reason };
    }
    if (!isNamed(world.target)) return { status: "wait", reason: CHANGED };
    guard.meant = request.meant;
    return { status: "ready" };
  };

  const activeElement = () => {
    let active = document.activeElement;
    while (active?.shadowRoot?.activeElement) active = active.shadowRoot.activeElement;
    return active;
  };
  /// Whether the element, or something in it, has the focus now.
  const takeFocus = (element) => {
    const hasFocus = () => someAbove(activeElement(), (node) => node === element);
    if (!hasFocus()) element.focus({ preventScroll: true });
    return hasFocus();
  };
  const tell = (element) => {
    element.dispatchEvent(new Event("input", { bubbles: true, composed: true }));
    element.dispatchEvent(new Event("change", { bubbles: true }));
    return { status: "done" };
  };

  /// The page may have changed or replaced the element because of the focus. Null, or the
  /// answer in that case.
  const afterFocus = (element) => {
    const reason = whyNotReady(element) ?? (isNamed(element) && isMeant(world.named, request.meant) ? null : CHANGED);
    return reason ? { status: "wait", reason } : settle(element);
  };

  const textIn = (element) => (isTyped(element) ? element.value : element.textContent);
  const startFill = (element) => {
    const { value } = request;
    if (element.localName === "input" && SET_TYPES.includes(element.type)) {
      if (element.value === accepted(element, value)) return { status: "done" };
      element.focus({ preventScroll: true });
      const changed = afterFocus(element);
      if (changed) return changed;
      element.value = accepted(element, value);
      // The page may leave because of these events, and the answer be lost.
      report("hit");
      return tell(element);
    }
    const isField = isTyped(element);
    const host = isField ? element : editingHost(element);
    if (!takeFocus(host)) return { status: "wait", reason: "it does not take the focus" };
    const changed = afterFocus(element);
    if (changed) return changed;
    if (isField) element.select();
    else selectionIn(element).selectAllChildren(element);
    if (value === "" && textIn(element) === "" && !element.validity?.badInput) return { status: "done" };
    world.before = textIn(element);
    arm(host, null);
    return { status: "ready" };
  };

  /// The options that are meant, or the answer when there is one that cannot be.
  const choose = (element) => {
    const options = [...element.options];
    const chosen = new Set();
    for (const value of request.values) {
      const label = normalize(value);
      const same = options.filter((option) => option.value === value);
      const all = same.length > 0 ? same : options.filter((option) => normalize(option.label) === label);
      if (all.length === 0) return { status: "option", reason: `there is no option '${value}' in ${describe(element)}` };
      const option = all.find((one) => !one.matches(":disabled, optgroup:disabled *"));
      if (!option) return { status: "wait", reason: `the option '${value}' is disabled` };
      chosen.add(option);
    }
    return { status: "ok", options, chosen };
  };
  const select = (element) => {
    const first = choose(element);
    if (first.status !== "ok") return first;
    element.focus({ preventScroll: true });
    const changed = afterFocus(element);
    if (changed) return changed;
    const { options, chosen, ...failure } = choose(element);
    if (failure.status !== "ok") return failure;
    if (options.every((option) => option.selected === chosen.has(option))) return { status: "done" };
    if (element.multiple) for (const option of options) option.selected = chosen.has(option);
    else element.selectedIndex = options.indexOf([...chosen][0]);
    report("hit");
    return tell(element);
  };

  /// Looks whether the element is ready, and then acts on it, or arms the guard for the input
  /// that follows. The page runs in between only when a first try has failed: the mouse then
  /// waits until the element rests, which `hold` finds out otherwise.
  const start = async () => {
    const found = pick();
    if (found.status !== "ok") return found;
    // The text of a label stands for its control, except for the mouse.
    const { element: named } = found;
    const element = request.action !== "click" && named.localName === "label" && named.control ? named.control : named;
    const settled = settle(element);
    if (settled) return settled;
    const before = whyNotReady(element);
    if (before) return { status: "wait", reason: before };
    // A key needs no way for the mouse.
    let point = {};
    if (request.action !== "press") {
      point = aim(element);
      if (point.reason) {
        // What is fixed at one side of the view can cover some places and not others.
        const block = ["center", "end", "start", "nearest"][request.attempt] ?? "center";
        element.scrollIntoView({ block, inline: "center", behavior: "instant" });
        point = aim(element);
      }
    }
    world.target = element;
    world.named = named;
    if (request.is_mouse && request.attempt > 0) {
      if (!(await isStill(element, 2))) return { status: "wait", reason: MOVING };
      const changed = settle(element);
      if (changed) return changed;
      const after = whyNotReady(element);
      if (after) return { status: "wait", reason: after };
      point = aim(element);
    }
    if (point.reason) return { status: "wait", reason: point.reason };
    if (!isNamed(element) || !isMeant(named, request.meant)) return { status: "wait", reason: CHANGED };
    if (request.action === "fill") return startFill(element);
    if (request.action === "select") return select(element);
    if (request.action === "press") {
      if (!takeFocus(element)) return { status: "wait", reason: "it does not take the focus" };
      const changed = afterFocus(element);
      if (changed) return changed;
      arm(element, null);
      return { status: "ready" };
    }
    arm(element, point);
    return { status: "ready", x: point.x, y: point.y, is_frame: point.hit.matches(FRAMES) };
  };

  const finish = () => {
    const { guard, target } = world;
    // In a document that came later, nothing seen means that nothing was pressed.
    let state = guard?.token !== request.token || (guard.is_next && guard.state === "armed") ? "gone" : guard.state;
    const hasTaken = Boolean(target && guard?.hasTaken());
    guard?.disarm();
    const before = world.before;
    world.target = world.named = world.before = null;
    if (!target) return { status: "ok", state };
    if (state === "armed" && request.is_mouse) {
      const top = hitAt(guard.point.x, guard.point.y);
      if (top?.matches(FRAMES) && !belongs(top, target)) state = "missed";
    }
    // The page took it away before the click, which then went nowhere.
    if (state === "hit" && request.is_mouse && guard.is_node && !guard.has_click && !target.isConnected) state = "cut";
    const isFill = request.action === "fill";
    const text = isFill && textIn(target);
    return {
      status: "ok",
      state,
      is_filled: isFill && text === request.value,
      // Editors of a page often stop the input and change the text themselves.
      is_edited: isFill && (hasTaken || text !== before),
      is_detached: !target.isConnected,
      checked: checkedOf(target),
    };
  };

  // Reading.

  const valueOf = (element) => (isOneOf(element, "button input output select textarea") ? element.value : null);
  const look = () => {
    const found = pick();
    if (found.status !== "ok") return found;
    const { element, count } = found;
    const answer = { status: "ok", count };
    switch (request.want) {
      case "visible":
        return { ...answer, is_visible: isVisible(element) };
      case "checked":
        return { ...answer, checked: checkedOf(element.localName === "label" && element.control ? element.control : element) };
      case "text":
        return { ...answer, text: element.textContent };
    }
    const own = request.want === "text_match" ? normalize(element.textContent) : valueOf(element);
    if (own === null) return { status: "wrong", reason: `${describe(element)}: it has no value` };
    if (request.want === "value") return { ...answer, text: own };
    if (request.want === "value_match") return { ...answer, holds: own === request.expected, text: shorten(own, 200) };
    const expected = normalize(request.expected);
    return { ...answer, holds: request.is_part ? own.includes(expected) : own === expected, text: shorten(own, 200) };
  };

  /// More of them would only cover the page.
  const MAX_BOXES = 20;
  const boxes = () => {
    const all = whyInvalid(request.selector) ? [] : findAll(request.selector);
    const meant = request.index == null ? all.slice(0, MAX_BOXES) : [all.at(request.index)].filter(Boolean);
    const found = meant.map((element) => element.getBoundingClientRect()).map(({ left, top, width, height }) => [left, top, width, height]);
    return { status: "ok", count: all.length, boxes: found, width: innerWidth };
  };

  if (node) {
    if (!node.isConnected) return { status: "stale", reason: "it was removed from the page" };
    if (node.ownerDocument !== document) return { status: "stale", reason: "it belongs to another document" };
    if (!(node instanceof Element)) return { status: "wrong", reason: `${node.nodeName} is not an element` };
  }
  switch (request.op) {
    case "count": {
      const invalid = whyInvalid(request.selector);
      return invalid ? { status: "invalid", reason: invalid } : { status: "ok", count: findAll(request.selector).length };
    }
    case "look":
      return look();
    case "boxes":
      return boxes();
    case "start":
      return start();
    case "hold":
      return hold();
    case "finish":
      return finish();
    case "url":
      return { status: "ok", text: location.href };
  }
}
