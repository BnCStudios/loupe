// Keeps a press that was meant for one document from doing anything in the next one, for
// locator.zig. Runs there before all else, in the world of locator.js, whose `finish` finds
// the guard and what it saw. Here every press is wrong.
(request) => {
  "use strict";
  if (top !== self) return;
  const world = (globalThis.loupe ??= { target: null, named: null, before: null, guard: null });
  const MOUSE_EVENTS = ["pointerdown", "mousedown", "pointerup", "mouseup", "click", "auxclick", "contextmenu"];
  const KEY_EVENTS = ["keydown", "beforeinput", "keypress", "input", "keyup"];
  const FIRST_EVENTS = ["pointerdown", "mousedown", "keydown", "beforeinput"];
  const types = request.is_mouse ? MOUSE_EVENTS : KEY_EVENTS;
  const guard = {
    token: request.token,
    state: "armed",
    is_next: true,
    disarm: () => {
      clearTimeout(timer);
      for (const type of types) removeEventListener(type, onEvent, true);
      if (world.guard === guard) world.guard = null;
    },
  };
  const onEvent = (event) => {
    if (!event.isTrusted) return;
    if (request.is_mouse && Math.hypot(event.clientX - request.point.x, event.clientY - request.point.y) > 1.5) return;
    // The end of a press can come alone: an earlier document had the start, or Chrome dropped
    // it because nothing was painted yet. It says nothing about the press.
    if (guard.state === "armed" && FIRST_EVENTS.includes(event.type)) {
      guard.state = "missed";
      globalThis.loupeReport?.(JSON.stringify({ token: request.token, state: guard.state }));
    }
    event.stopImmediatePropagation();
    // Without this one there would be no `mousedown`, whose default is to move the focus.
    if (event.type !== "pointerdown") event.preventDefault();
  };
  const timer = setTimeout(guard.disarm, request.expires_ms);
  for (const type of types) addEventListener(type, onEvent, { capture: true, passive: false });
  world.guard = guard;
}
