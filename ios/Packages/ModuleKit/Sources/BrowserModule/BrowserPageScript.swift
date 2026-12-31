import Foundation

/// The JavaScript the agent's page actions run (`BrowserActions`), all of it. Each script is the body of an async
/// function given to `BrowserPage.runScript`, which runs it in a content world of its own: it shares the page's DOM but not
/// its variables, so the page can't see or replace anything here.
///
/// Every script answers with JSON text: its result, or `{"failure": "<BrowserActionFailure case>"}`. Page text is made
/// well-formed first, since a lone surrogate would make the whole answer unreadable. DOM methods are called through their
/// prototypes where a form's fields could shadow them (`<input name="matches">`).
enum BrowserPageScript {
    /// Which document is there: `{url, hasBody}`. For a page that is still loading after the wait.
    static let progress = #"""
    return JSON.stringify({ url: location.href, hasBody: document.body !== null });
    """#

    /// Arguments: `maxTextLength`, `maxElements`. Tags the elements it lists with their ref.
    static let read = common + #"""
    const full = document.body?.innerText ?? document.documentElement?.textContent ?? "";
    for (const el of queryAll(`[${REF}]`)) el.removeAttribute(REF);
    const elements = [];
    for (const el of queryAll(INTERACTIVE)) {
      if (elements.length >= maxElements) break;
      if (!isShown(el)) continue;
      const ref = elements.length + 1;
      el.setAttribute(REF, String(ref));
      elements.push(describe(el, ref));
    }
    return answer({
      url: location.href, title: document.title,
      text: cut(full, maxTextLength), textTruncated: full.length > maxTextLength,
      elements,
    });
    """#

    /// Arguments: `target` (`{ref}`, `{selector}` or `{text}`). Sends the events a tap does, then the click.
    static let click = common + #"""
    const { el, failure } = find(target);
    if (failure) return answer({ failure });
    if (isDisabled(el)) return answer({ failure: "elementDisabled" });
    el.scrollIntoView({ block: "center", inline: "nearest", behavior: "instant" });
    const box = el.getBoundingClientRect();
    const at = {
      bubbles: true, cancelable: true, composed: true, button: 0, detail: 1,
      clientX: box.left + box.width / 2, clientY: box.top + box.height / 2,
    };
    const pointer = { ...at, pointerId: 1, pointerType: "touch", isPrimary: true };
    el.dispatchEvent(new PointerEvent("pointerdown", { ...pointer, buttons: 1 }));
    el.dispatchEvent(new MouseEvent("mousedown", { ...at, buttons: 1 }));
    if (typeof el.focus === "function") el.focus({ preventScroll: true });
    el.dispatchEvent(new PointerEvent("pointerup", pointer));
    el.dispatchEvent(new MouseEvent("mouseup", at));
    if (typeof el.click === "function") el.click(); else el.dispatchEvent(new MouseEvent("click", at));
    return answer({});
    """#

    /// Arguments: `target` (`{ref}` or `{selector}`), `text`, `submit`.
    static let type = common + #"""
    const { el, failure } = find(target);
    if (failure) return answer({ failure });
    if (isDisabled(el)) return answer({ failure: "elementDisabled" });
    const tag = el.localName;
    const isField = tag === "textarea" || (tag === "input" && !UNTYPED.includes(el.type));
    if (!(isField && !el.readOnly) && tag !== "select" && !el.isContentEditable) return answer({ failure: "elementNotEditable" });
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
      if (text === "") document.execCommand("delete"); else document.execCommand("insertText", false, text);
    }
    if (submit) {
      // A turn of the page's event loop, so a page that renders from its fields has taken the text in.
      await new Promise((resolve) => setTimeout(resolve, 0));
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
        const button = [...field.getRootNode().querySelectorAll("button, input")].find((b) => b.form === form && ["submit", "image"].includes(b.type));
        if (!button) HTMLFormElement.prototype.requestSubmit.call(form);
        else if (field.localName !== "input" && !isDisabled(button)) button.click();
      }
      field.dispatchEvent(new KeyboardEvent("keyup", key));
    }
    """#

    private static let common = #"""
    const REF = "data-superapp-ref";
    const INTERACTIVE = [
      "a[href]", "button", "input:not([type=hidden])", "textarea", "select", "summary",
      "[contenteditable='']", "[contenteditable=true]", "[contenteditable=plaintext-only]", "[onclick]",
      ...["button", "link", "checkbox", "switch", "radio", "tab", "menuitem", "menuitemcheckbox", "menuitemradio", "option",
          "combobox", "searchbox", "textbox"].map((role) => `[role=${role}]`),
    ].join(",");
    const BUTTONS = ["button", "submit", "reset", "image"];
    const UNTYPED = [...BUTTONS, "checkbox", "radio", "file", "range", "color", "hidden"];
    const MAX_LABEL = 200, MAX_VALUE = 500, MAX_HREF = 4096;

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
        for (const el of root.querySelectorAll("*")) {
          if (Element.prototype.matches.call(el, selector)) found.push(el);
          if (el.shadowRoot instanceof ShadowRoot) visit(el.shadowRoot);
        }
      };
      visit(document);
      return found;
    }
    function hasBox(el) {
      const box = Element.prototype.getBoundingClientRect.call(el);
      return box.width > 0 && box.height > 0;
    }
    function isVisible(el) {
      return Element.prototype.checkVisibility.call(el, { checkVisibilityCSS: true }) && (hasBox(el) || [...el.children].some(hasBox));
    }
    // A styled checkbox often hides the real one and shows only its label.
    function isShown(el) {
      return isVisible(el) || [...(el.labels ?? [])].some(isVisible);
    }
    function isDisabled(el) {
      return Element.prototype.matches.call(el, ":disabled") || el.getAttribute("aria-disabled") === "true";
    }
    function kindOf(el) {
      const role = el.getAttribute("role");
      switch (el.localName) {
        case "textarea": case "select": return el.localName;
        case "button": case "summary": return "button";
        case "input":
          if (BUTTONS.includes(el.type)) return "button";
          return el.type === "checkbox" || el.type === "radio" ? el.type : "input";
      }
      if (el.isContentEditable) return "textarea";
      switch (role) {
        case "button": case "tab": case "menuitem": return "button";
        case "checkbox": case "switch": case "menuitemcheckbox": return "checkbox";
        case "radio": case "menuitemradio": return "radio";
      }
      return el.localName === "a" || role === "link" ? "link" : "other";
    }
    function labelOf(el) {
      const referenced = (el.getAttribute("aria-labelledby") ?? "").split(/\s+/).filter(Boolean)
        .map((id) => el.getRootNode().getElementById?.(id)?.textContent).join(" ");
      const isField = ["input", "textarea", "select"].includes(el.localName) || el.isContentEditable;
      const candidates = [
        referenced, el.getAttribute("aria-label"),
        [...(el.labels ?? [])].map((label) => label.innerText).join(" "),
        el.localName === "input" && BUTTONS.includes(el.type) ? el.value : "",
        isField ? "" : el.innerText,
        el.getAttribute("placeholder"), el.getAttribute("alt"), el.getAttribute("title"),
        isField ? "" : el.querySelector("img[alt], svg[aria-label]")?.getAttribute("alt") ?? el.querySelector("svg[aria-label]")?.getAttribute("aria-label"),
        el.querySelector("svg title")?.textContent,
        el.getAttribute("name"),
      ];
      return cut(candidates.map(squash).find(Boolean) ?? "", MAX_LABEL);
    }
    function valueOf(el, kind) {
      if (kind === "checkbox" || kind === "radio") return (el.checked ?? el.getAttribute("aria-checked") === "true") ? "checked" : "unchecked";
      if (kind === "select") return squash([...el.selectedOptions].map((option) => option.text).join(", "));
      if (kind === "input") return ["password", "file"].includes(el.type) ? undefined : el.value;
      if (kind === "textarea") return el.localName === "textarea" ? el.value : el.innerText;
      return undefined;
    }
    function describe(el, ref) {
      const kind = kindOf(el);
      const value = valueOf(el, kind);
      return {
        ref, kind, label: labelOf(el),
        href: el.localName === "a" && typeof el.href === "string" && el.href !== "" && el.href.length <= MAX_HREF ? el.href : undefined,
        inputType: el.localName === "input" ? el.type : undefined,
        value: value === undefined ? undefined : cut(value, MAX_VALUE),
      };
    }
    // `{el}`, or `{failure}`.
    function find({ ref, selector, text }) {
      let el;
      if (ref !== undefined) {
        el = queryAll(`[${REF}="${ref}"]`)[0];
      } else if (selector !== undefined) {
        let matches;
        try { matches = queryAll(selector); } catch { return { failure: "invalidSelector" }; }
        el = matches.find(isShown) ?? matches[0];
      } else {
        el = findByText(squash(text).toLowerCase());
      }
      return el ? { el } : { failure: "noSuchElement" };
    }
    // An interactive element whose label or text is `wanted`, else holds it; else any visible element with that text, since a
    // page can make anything clickable.
    function findByText(wanted) {
      const named = queryAll(INTERACTIVE).filter(isShown).map((el) => ({ el, names: [labelOf(el), squash(el.innerText)].map((name) => name.toLowerCase()) }));
      const plain = () => queryAll("*").filter((el) => isVisible(el))
        .map((el) => ({ el, names: [...el.childNodes].filter((node) => node.nodeType === Node.TEXT_NODE).map((node) => squash(node.data).toLowerCase()) }));
      const pick = (list, test) => list.find(({ names }) => names.some(test))?.el;
      const whole = (name) => name === wanted, part = (name) => name.includes(wanted);
      const exact = pick(named, whole);
      if (exact) return exact;
      const others = plain();
      return pick(others, whole) ?? pick(named, part) ?? pick(others, part);
    }

    """#
}
