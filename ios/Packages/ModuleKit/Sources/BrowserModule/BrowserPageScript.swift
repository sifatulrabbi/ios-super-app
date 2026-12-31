import Foundation

/// The JavaScript the agent's page actions run (`BrowserActions`), all of it. Each script but `watch` is the body of an async
/// function given to `BrowserPage.runScript`, which runs it in a content world of its own: it shares the page's DOM but not
/// its variables, so the page can't see or replace anything here.
///
/// Every such script answers with JSON text: its result, or `{"failure": "<BrowserActionFailure case>"}`. Page text is made
/// well-formed first, since a lone surrogate would make the whole answer unreadable. A document's or a form's members are
/// reached with `own` and `call`, since the page's named elements hide them, in this world too (`<img name="title">`).
enum BrowserPageScript {
    /// What this world remembers of a document for as long as that lives, the back/forward cache included. Under a symbol,
    /// since the page's named elements are found as variables here too (`<img name="kept">`), but only by a string.
    private static let store = #"(globalThis[Symbol.for("superapp")] ??= { readID: undefined, listed: [], passwords: new WeakSet() })"#

    /// Runs by itself at each document's start, in the same world, and remembers every password field: "Show password" turns
    /// it into a text field, maybe before any other script here runs. In the document it sees each one come and change;
    /// inside a shadow root, which a document's observer doesn't reach, it sees one that gets the focus or some input.
    static let watch = #"""
    (() => {
      const { passwords } = \#(store);
      const keep = (node) => {
        if (node instanceof HTMLInputElement && node.type === "password") passwords.add(node);
      };
      new MutationObserver((records) => {
        for (const { target, oldValue, addedNodes } of records) {
          // Its type before the change: it may have come and changed before this ran.
          if (/^password$/i.test(oldValue)) passwords.add(target);
          keep(target);
          for (const node of addedNodes) {
            keep(node);
            if (node instanceof Element) Element.prototype.querySelectorAll.call(node, "input[type=password]").forEach(keep);
          }
        }
      }).observe(document, { subtree: true, childList: true, attributeFilter: ["type"], attributeOldValue: true });
      for (const name of ["focusin", "input"]) addEventListener(name, (event) => keep(event.composedPath()[0]), { capture: true });
    })();
    """#

    /// Which document is there: `{url, hasBody}`. For a page that is still loading after the wait.
    static let progress = #"""
    return JSON.stringify({ url: location.href, hasBody: document.body !== null });
    """#

    /// Arguments: `maxTextLength`, `maxElements`, `readID` (this read's number in its tab). Keeps the elements it lists, in
    /// this world, for `target`'s refs: the page can't see that it was read, nor change what a ref names.
    static let read = common + #"""
    const body = own(document, "body"), root = own(document, "documentElement");
    const full = (body && own(body, "innerText")) ?? root?.textContent ?? "";
    const elements = [], listed = [];
    for (const el of queryAll(INTERACTIVE)) {
      if (elements.length >= maxElements) break;
      if (!isShown(el)) continue;
      listed.push(el);
      elements.push(describe(el, listed.length));
    }
    kept.readID = readID;
    kept.listed = listed;
    return answer({
      url: location.href, title: own(document, "title"),
      text: cut(full, maxTextLength), textTruncated: full.length > maxTextLength,
      elements,
    });
    """#

    /// Arguments: `target` (`{ref}`, `{selector}` or `{text}`), `readID` (the tab's latest read, whose refs count),
    /// `expires` (when the caller stops waiting, after which nothing is done). Sends the events a tap does, then the click.
    static let click = common + #"""
    if (Date.now() > expires) return answer({ failure: "scriptFailed" });
    const { el, failure } = find(target);
    if (failure) return answer({ failure });
    if (isDisabled(el)) return answer({ failure: "elementDisabled" });
    call(el, "scrollIntoView", { block: "center", inline: "nearest", behavior: "instant" });
    const box = call(el, "getBoundingClientRect");
    const at = {
      bubbles: true, cancelable: true, composed: true, button: 0, detail: 1,
      clientX: box.left + box.width / 2, clientY: box.top + box.height / 2,
    };
    const pointer = { ...at, pointerId: 1, pointerType: "touch", isPrimary: true };
    const send = (event) => call(el, "dispatchEvent", event);
    send(new PointerEvent("pointerdown", { ...pointer, buttons: 1 }));
    send(new MouseEvent("mousedown", { ...at, buttons: 1 }));
    if (own(el, "focus")) call(el, "focus", { preventScroll: true });
    send(new PointerEvent("pointerup", pointer));
    send(new MouseEvent("mouseup", at));
    if (own(el, "click")) call(el, "click"); else send(new MouseEvent("click", at));
    return answer({});
    """#

    /// Arguments: `target` (`{ref}` or `{selector}`), `readID`, `expires`, `text`, `submit`.
    static let type = common + #"""
    if (Date.now() > expires) return answer({ failure: "scriptFailed" });
    const { el, failure } = find(target);
    if (failure) return answer({ failure });
    if (isDisabled(el)) return answer({ failure: "elementDisabled" });
    const tag = own(el, "localName");
    const isField = tag === "textarea" || (tag === "input" && !UNTYPED.includes(el.type));
    if (!(isField && !el.readOnly) && tag !== "select" && !own(el, "isContentEditable")) return answer({ failure: "elementNotEditable" });
    el.scrollIntoView({ block: "center", inline: "nearest", behavior: "instant" });
    el.focus({ preventScroll: true });
    if (tag === "select") {
      const wanted = squash(text).toLowerCase();
      const options = [...el.options].filter((option) => !option.disabled);
      const option = options.find((o) => o.value === text) ?? options.find((o) => squash(o.text).toLowerCase() === wanted);
      if (!option) return answer({ failure: "noSuchOption" });
      el.selectedIndex = option.index;
      sendEdited(el);
    } else if (isField) {
      // The prototype's own setter: a framework that watches the field through its `value` property still sees a change.
      const prototype = tag === "textarea" ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(prototype, "value").set.call(el, text);
      if (text !== "" && el.value === "") return answer({ failure: "textNotAccepted" });
      sendEdited(el);
    } else {
      // Rich text editors keep their own model of the text and follow the browser's editing events, which this sends.
      const selection = getSelection();
      selection.selectAllChildren(el);
      if (text === "") call(document, "execCommand", "delete"); else call(document, "execCommand", "insertText", false, text);
    }
    if (submit) {
      // A turn of the page's event loop, so a page that renders from its fields has taken the text in.
      await new Promise((resolve) => setTimeout(resolve, 0));
      if (Date.now() > expires) return answer({ failure: "scriptFailed" });
      pressEnter(el);
    }
    return answer({});

    function sendEdited(field) {
      field.dispatchEvent(new InputEvent("input", { bubbles: true, composed: true, inputType: "insertText", data: text }));
      field.dispatchEvent(new Event("change", { bubbles: true }));
    }

    // Enter as a browser handles it: unless the page took the key, the field's form is submitted through its first submit
    // button, or directly when it has none. For an <input> WebKit presses the button itself, and a page that cancels that
    // press sends no `submit` event, so it is never pressed again here.
    function pressEnter(field) {
      const key = { key: "Enter", code: "Enter", keyCode: 13, which: 13, bubbles: true, cancelable: true, composed: true };
      let submitted = false;
      const seen = () => { submitted = true; };
      addEventListener("submit", seen, { capture: true });
      const goesOn = field.dispatchEvent(new KeyboardEvent("keydown", key)) && field.dispatchEvent(new KeyboardEvent("keypress", { ...key, charCode: 13 }));
      removeEventListener("submit", seen, { capture: true });
      const form = field.form ?? field.closest("form");
      if (goesOn && !submitted && form) {
        const button = [...call(field.getRootNode(), "querySelectorAll", "button, input")].find((b) => b.form === form && ["submit", "image"].includes(b.type));
        if (!button) HTMLFormElement.prototype.requestSubmit.call(form);
        else if (field.localName !== "input" && !isDisabled(button)) button.click();
      }
      field.dispatchEvent(new KeyboardEvent("keyup", key));
    }
    """#

    private static let common = #"""
    const kept = \#(store);
    // Those `watch` can't see: in a shadow root, and not used yet.
    for (const el of queryAll("input[type=password]")) kept.passwords.add(el);
    const INTERACTIVE = [
      "a[href]", "button", "input:not([type=hidden])", "textarea", "select", "summary",
      "[contenteditable='']", "[contenteditable=true]", "[contenteditable=plaintext-only]", "[onclick]",
      ...["button", "link", "checkbox", "switch", "radio", "tab", "menuitem", "menuitemcheckbox", "menuitemradio", "option",
          "combobox", "searchbox", "textbox"].map((role) => `[role=${role}]`),
    ].join(",");
    const BUTTONS = ["button", "submit", "reset", "image"];
    const UNTYPED = [...BUTTONS, "checkbox", "radio", "file", "range", "color", "hidden"];
    const MAX_LABEL = 200, MAX_VALUE = 500, MAX_HREF = 4096;

    // A member of the node itself, whatever the page's named elements put in its place.
    function own(node, name) {
      return Reflect.get(Object.getPrototypeOf(node), name, node);
    }
    function call(node, name, ...args) {
      return own(node, name).apply(node, args);
    }
    function attribute(el, name) {
      return call(el, "getAttribute", name);
    }
    function answer(value) {
      return JSON.stringify(value, (key, item) => (typeof item === "string" ? item.toWellFormed() : item));
    }
    // Never cuts a character's surrogate pair in half.
    function cut(text, length) {
      return text.length > length ? text.slice(0, length).replace(/[\uD800-\uDBFF]$/, "") : text;
    }
    function squash(text) {
      return (text ?? "").replace(/\s+/g, " ").trim();
    }
    // Every match in page order, open shadow roots included.
    function queryAll(selector) {
      const found = [];
      const visit = (root) => {
        for (const el of call(root, "querySelectorAll", "*")) {
          if (call(el, "matches", selector)) found.push(el);
          const inner = own(el, "shadowRoot");
          if (inner) visit(inner);
        }
      };
      visit(document);
      return found;
    }
    function hasBox(el) {
      const box = call(el, "getBoundingClientRect");
      return box.width > 0 && box.height > 0;
    }
    function isVisible(el) {
      return call(el, "checkVisibility", { checkVisibilityCSS: true }) && (hasBox(el) || [...own(el, "children")].some(hasBox));
    }
    // A styled checkbox often hides the real one and shows only its label.
    function isShown(el) {
      return isVisible(el) || [...(own(el, "labels") ?? [])].some(isVisible);
    }
    function isDisabled(el) {
      return call(el, "matches", ":disabled") || attribute(el, "aria-disabled") === "true";
    }
    function kindOf(el) {
      const tag = own(el, "localName"), role = attribute(el, "role");
      switch (tag) {
        case "textarea": case "select": return tag;
        case "button": case "summary": return "button";
        case "input":
          if (BUTTONS.includes(el.type)) return "button";
          return el.type === "checkbox" || el.type === "radio" ? el.type : "input";
      }
      if (own(el, "isContentEditable")) return "textarea";
      switch (role) {
        case "button": case "tab": case "menuitem": return "button";
        case "checkbox": case "switch": case "menuitemcheckbox": return "checkbox";
        case "radio": case "menuitemradio": return "radio";
      }
      return tag === "a" || role === "link" ? "link" : "other";
    }
    function labelOf(el) {
      const tag = own(el, "localName"), root = call(el, "getRootNode");
      const referenced = (attribute(el, "aria-labelledby") ?? "").split(/\s+/).filter(Boolean)
        .map((id) => call(root, "getElementById", id)).map((named) => named && own(named, "textContent")).join(" ");
      const isField = ["input", "textarea", "select"].includes(tag) || own(el, "isContentEditable");
      const pictured = call(el, "querySelector", "img[alt], svg[aria-label]");
      const candidates = [
        referenced, attribute(el, "aria-label"),
        [...(own(el, "labels") ?? [])].map((label) => label.innerText).join(" "),
        tag === "input" && BUTTONS.includes(el.type) ? el.value : "",
        isField ? "" : own(el, "innerText"),
        attribute(el, "placeholder"), attribute(el, "alt"), attribute(el, "title"),
        isField ? "" : pictured?.getAttribute("alt") ?? pictured?.getAttribute("aria-label"),
        call(el, "querySelector", "svg title")?.textContent,
        attribute(el, "name"),
      ];
      return cut(candidates.map(squash).find(Boolean) ?? "", MAX_LABEL);
    }
    // Holds a password, even while the page shows it: one seen as a password field, or one that says so.
    function holdsPassword(el) {
      return kept.passwords.has(el) || getComputedStyle(el).webkitTextSecurity !== "none"
        || /(current|new)-password/i.test(attribute(el, "autocomplete"))
        || /passw|pwd|passcode/i.test([attribute(el, "name"), attribute(el, "id"), labelOf(el)].join(" "));
    }
    function valueOf(el, kind) {
      if ((kind === "input" || kind === "textarea") && holdsPassword(el)) return undefined;
      if (kind === "checkbox" || kind === "radio") return (el.checked ?? attribute(el, "aria-checked") === "true") ? "checked" : "unchecked";
      if (kind === "select") return squash([...el.selectedOptions].map((option) => option.text).join(", "));
      if (kind === "input") return el.type === "file" ? undefined : el.value;
      if (kind === "textarea") return own(el, "localName") === "textarea" ? el.value : own(el, "innerText");
      return undefined;
    }
    function describe(el, ref) {
      const tag = own(el, "localName"), kind = kindOf(el);
      const value = valueOf(el, kind);
      return {
        ref, kind, label: labelOf(el),
        href: tag === "a" && typeof el.href === "string" && el.href !== "" && el.href.length <= MAX_HREF ? el.href : undefined,
        inputType: tag === "input" ? el.type : undefined,
        value: value === undefined ? undefined : cut(value, MAX_VALUE),
      };
    }
    // Whether the selector asks about a `value` attribute. Some pages copy a password there, and which selectors match would
    // then spell it out. With no escape, comment, line break or url() in it, a quote always starts a text that the next one
    // ends, so `[name="a[value]"]` is told apart. Any other selector is read in the engine's own spelling, where an escape or
    // a comment hides nothing, quoted text included: the engine writes some quotes unescaped, and a selector could use one
    // to make the real question look quoted.
    function asksForValue(selector) {
      let asked = selector.replace(/"[^"]*(?:"|$)|'[^']*(?:'|$)/g, "''");
      if (/[\\\n\r\f]|\/\*|url\(/i.test(selector)) {
        const sheet = new CSSStyleSheet();
        sheet.insertRule(`${selector} {}`);
        asked = sheet.cssRules[0].selectorText;
      }
      // The end of the text closes a bracket left open.
      return /\[\s*(?:[^\]|]*\|)?value\s*(?:[~|^$*]?=|\]|$)/i.test(asked);
    }
    // `{el}`, or `{failure}`.
    function find({ ref, selector, text }) {
      let el;
      if (ref !== undefined) {
        // A page kept from before, or one never read, has another read's list or none.
        el = kept.readID === readID ? kept.listed[ref - 1] : undefined;
        if (el && !own(el, "isConnected")) el = undefined;
      } else if (selector !== undefined) {
        let matches;
        try {
          matches = queryAll(selector);
          if (asksForValue(selector)) return { failure: "invalidSelector" };
        } catch {
          return { failure: "invalidSelector" };
        }
        el = matches.find(isShown) ?? matches[0];
      } else {
        el = findByText(squash(text).toLowerCase());
      }
      return el ? { el } : { failure: "noSuchElement" };
    }
    // An interactive element whose label or text is `wanted`, else holds it; else any visible element with that text, since a
    // page can make anything clickable.
    function findByText(wanted) {
      const named = queryAll(INTERACTIVE).filter(isShown).map((el) => ({ el, names: [labelOf(el), squash(own(el, "innerText"))].map((name) => name.toLowerCase()) }));
      const plain = () => queryAll("*").filter((el) => isVisible(el))
        .map((el) => ({ el, names: [...own(el, "childNodes")].filter((node) => node.nodeType === Node.TEXT_NODE).map((node) => squash(node.data).toLowerCase()) }));
      const pick = (list, test) => list.find(({ names }) => names.some(test))?.el;
      const whole = (name) => name === wanted, part = (name) => name.includes(wanted);
      const exact = pick(named, whole);
      if (exact) return exact;
      const others = plain();
      return pick(others, whole) ?? pick(named, part) ?? pick(others, part);
    }

    """#
}
