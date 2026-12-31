import Foundation
import Testing
import WebKit
import BrowserContracts
@testable import BrowserModule

/// The agent's page scripts in a real `WKWebView`, through the real page (`WebKitBrowserPage`), on HTML given as text: no
/// network, no window, and a data store that is never saved.
@MainActor struct BrowserPageScriptTests {
    /// A loaded page. Its own script can call `note(...)`, which `notes()` reads back.
    private func page(_ body: String, title: String = "Test") async throws -> WebKitBrowserPage {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let page = WebKitBrowserPage.make(configuration: configuration)
        let webView = try #require(page.webView as? WKWebView)
        webView.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        webView.loadHTMLString(
            """
            <!doctype html><title>\(title)</title>
            <script>const noted = []; function note(text) { noted.push(text); document.documentElement.dataset.notes = noted.join("|"); }</script>
            <body>\(body)</body>
            """,
            baseURL: URL(string: "https://example.com/page")
        )
        #expect(await eventually { !webView.isLoading })
        return page
    }

    private func notes(_ page: WebKitBrowserPage) async throws -> String { try await value("document.documentElement.dataset.notes ?? ''", in: page) }
    private func value(_ expression: String, in page: WebKitBrowserPage) async throws -> String { try await page.runScript("return String(\(expression))", arguments: [:]) }

    private struct Contents: Decodable {
        let url: String, title: String, text: String, textTruncated: Bool, elements: [ReadPage.Element]
        func ref(_ label: String) -> Int? { elements.first { $0.label == label }?.ref }
    }

    private func read(_ page: WebKitBrowserPage, maxTextLength: Int = 20_000, maxElements: Int = 300, readID: Int = 1) async throws -> Contents {
        let json = try await page.runScript(BrowserPageScript.read, arguments: ["maxTextLength": maxTextLength, "maxElements": maxElements, "readID": readID])
        return try JSONDecoder().decode(Contents.self, from: Data(json.utf8))
    }

    /// nil when it worked, else the failure's name.
    private func act(_ script: String, _ page: WebKitBrowserPage, _ arguments: [String: Any], readID: Int = 1, secondsLeft: Double = 60) async throws -> String? {
        let arguments = arguments.merging(["readID": readID, "expires": Date.now.addingTimeInterval(secondsLeft).timeIntervalSince1970 * 1_000]) { $1 }
        return try JSONDecoder().decode([String: String].self, from: Data(try await page.runScript(script, arguments: arguments).utf8))["failure"]
    }
    private func click(_ page: WebKitBrowserPage, _ target: [String: Any], readID: Int = 1) async throws -> String? {
        try await act(BrowserPageScript.click, page, ["target": target], readID: readID)
    }
    private func type(_ page: WebKitBrowserPage, _ target: [String: Any], _ text: String, submit: Bool = false) async throws -> String? {
        try await act(BrowserPageScript.type, page, ["target": target, "text": text, "submit": submit])
    }

    // MARK: Read

    @Test(.timeLimit(.minutes(1))) func readListsWhatCanBeUsedWithItsKindLabelAndValue() async throws {
        let page = try await page("""
        <h1>Welcome</h1>
        <a href="/next?a=1">Next   page</a> <a>no address</a>
        <button aria-label="Close">×</button> <input type="submit" value="Send">
        <label>Email <input type="email" name="email" value="a@b.c"></label>
        <input type="password" placeholder="Password" value="secret">
        <textarea title="Message">Dear</textarea>
        <select aria-label="Size"><option>Small<option selected>Large</select>
        <label><input type="checkbox" checked> Agree</label> <input type="radio" aria-label="Red">
        <div role="button">Menu</div> <div onclick="1">Card</div> <div contenteditable="true" aria-label="Note">Rich</div>
        <a href="#"><img alt="Logo" width="10" height="10"></a>
        """)
        let contents = try await read(page)
        #expect(contents.url == "https://example.com/page")
        #expect(contents.title == "Test")
        #expect(contents.text.contains("Welcome"))
        #expect(!contents.textTruncated)
        let expected: [ReadPage.Element] = [
            .init(ref: 1, kind: .link, label: "Next page", href: "https://example.com/next?a=1"),
            .init(ref: 2, kind: .button, label: "Close"),
            .init(ref: 3, kind: .button, label: "Send", inputType: "submit"),
            .init(ref: 4, kind: .input, label: "Email", inputType: "email", value: "a@b.c"),
            .init(ref: 5, kind: .input, label: "Password", inputType: "password"),
            .init(ref: 6, kind: .textarea, label: "Message", value: "Dear"),
            .init(ref: 7, kind: .select, label: "Size", value: "Large"),
            .init(ref: 8, kind: .checkbox, label: "Agree", inputType: "checkbox", value: "checked"),
            .init(ref: 9, kind: .radio, label: "Red", inputType: "radio", value: "unchecked"),
            .init(ref: 10, kind: .button, label: "Menu"),
            .init(ref: 11, kind: .other, label: "Card"),
            .init(ref: 12, kind: .textarea, label: "Note", value: "Rich"),
            .init(ref: 13, kind: .link, label: "Logo", href: "https://example.com/page#"),
        ]
        #expect(contents.elements == expected)
    }

    @Test(.timeLimit(.minutes(1))) func readKeepsAPasswordToItselfWhenThePageShowsIt() async throws {
        let page = try await page("""
        <input id="seen" type="password" aria-label="Seen" value="secret"><button onclick="document.getElementById('seen').type = 'text'">Show</button>
        <input autocomplete="section-a current-password" aria-label="Says so" value="secret">
        <input name="user_passwd" aria-label="Named so" value="secret"> <label>Your password <input value="secret"></label>
        <input style="-webkit-text-security: disc" aria-label="Masked by style" value="secret">
        <input aria-label="City" value="Dhaka">
        """)
        #expect(try await click(page, ["text": "Show"]) == nil)
        let contents = try await read(page)
        #expect(contents.elements.first?.inputType == "text")
        #expect(contents.elements.map(\.label) == ["Seen", "Show", "Says so", "Named so", "Your password", "Masked by style", "City"])
        #expect(contents.elements.compactMap(\.value) == ["Dhaka"])
    }

    /// "Show password" was tapped before any of these scripts ran, on fields nothing else marks as passwords.
    @Test(.timeLimit(.minutes(1)), arguments: [
        "field.type = 'text'", "field.setAttribute('type', 'text')", "field.removeAttribute('type')",
        "field.type = 'text'; field.name = ''; document.body.prepend(field)",
        "const added = document.createElement('div'); added.innerHTML = '<input TYPE=Password>'; document.body.append(added); added.firstChild.value = 'secret'; added.firstChild.type = 'text'; field.remove()",
    ]) func aPasswordShownBeforeTheFirstReadStaysOut(show: String) async throws {
        let page = try await page("<input id=field type=password aria-label='Mot de passe' value=secret><input aria-label=City value=Dhaka>")
        let webView = try #require(page.webView as? WKWebView)
        _ = try await webView.evaluateJavaScript("(() => { \(show) })()")
        let contents = try await read(page)
        #expect(contents.elements.compactMap(\.value) == ["Dhaka"])
        #expect(contents.elements.allSatisfy { $0.inputType == "text" })
    }

    /// The watcher doesn't see changes inside a shadow root, but does see what is entered there, also when the component was
    /// set up late and the page keeps the event from everyone else.
    @Test(.timeLimit(.minutes(1)), arguments: ["input", "focusin"]) func aPasswordEnteredInAShadowRootStaysOutOnceShown(event: String) async throws {
        let page = try await page("""
        <script>addEventListener("\(event)", (event) => event.stopImmediatePropagation(), { capture: true });</script><div id="host"></div>
        """)
        let webView = try #require(page.webView as? WKWebView)
        _ = try await webView.evaluateJavaScript("""
        const inner = document.getElementById("host").attachShadow({ mode: "open" });
        inner.innerHTML = '<input type="password" aria-label="Mot de passe"><input aria-label="City" value="Dhaka">';
        inner.firstChild.value = "secret";
        inner.firstChild.dispatchEvent(new Event("\(event)", { bubbles: true, composed: true }));
        inner.firstChild.type = "text"; 0
        """)
        let contents = try await read(page)
        #expect(contents.elements.map(\.label) == ["Mot de passe", "City"])
        #expect(contents.elements.map(\.value) == [nil, "Dhaka"])
    }

    /// Each document gets its own watcher, and the page can't tell that it is there.
    @Test(.timeLimit(.minutes(1))) func theNextDocumentIsWatchedToo() async throws {
        let page = try await page("First")
        let webView = try #require(page.webView as? WKWebView)
        webView.loadHTMLString("<title>Second</title><input id=field type=password aria-label=Code value=secret>", baseURL: URL(string: "https://example.com/second"))
        #expect(await eventually { !webView.isLoading })
        _ = try await webView.evaluateJavaScript("document.getElementById('field').type = 'text'")
        #expect(try await read(page).elements == [ReadPage.Element(ref: 1, kind: .input, label: "Code", inputType: "text")])
        #expect(try await webView.evaluateJavaScript("Object.getOwnPropertySymbols(globalThis).length") as? Int == 0)
    }

    /// The page's named elements are found as variables in every world.
    @Test(.timeLimit(.minutes(1)), arguments: ["<img name=kept>", "<iframe name=kept></iframe>", "<form id=kept></form>", "<div id=kept></div>", "<img name=superapp>"])
    func anElementNamedLikeTheScriptsStoreChangesNothing(element: String) async throws {
        let page = try await page(element + "<input type=password aria-label=Secret value=secret>")
        #expect(try await read(page).elements.map(\.label) == ["Secret"])
        #expect(try await type(page, ["ref": 1], "new") == nil)
    }

    @Test(.timeLimit(.minutes(1))) func readLeavesOutWhatIsHiddenButKeepsAStyledCheckbox() async throws {
        let page = try await page("""
        <button style="display:none">Gone</button> <button style="visibility:hidden">Unseen</button>
        <div style="display:none"><a href="/x">Inside</a></div> <input type="hidden" name="token" value="t">
        <button style="margin-top:5000px">Far down</button>
        <label>Remember me <input type="checkbox" style="display:none"></label>
        """)
        let contents = try await read(page)
        #expect(contents.elements.map(\.label) == ["Far down", "Remember me"])
        #expect(try await click(page, ["ref": 2]) == nil)
        #expect(try await read(page).elements.last?.value == "checked")
    }

    @Test(.timeLimit(.minutes(1))) func readCutsTheTextAndTheListAndNumbersAfresh() async throws {
        let page = try await page("<p>abc😀def</p><button>1</button><button>2</button><button>3</button>")
        let cut = try await read(page, maxTextLength: 4, maxElements: 2)
        #expect(cut.text == "abc", "An emoji is never cut in half")
        #expect(cut.textTruncated)
        #expect(cut.elements.map(\.label) == ["1", "2"])
        _ = try await value("document.querySelector('button').remove()", in: page)
        let again = try await read(page)
        #expect(again.elements.map(\.label) == ["2", "3"])
        #expect(again.elements.map(\.ref) == [1, 2])
    }

    /// The page shares the DOM, so a mark there could be moved to another element, or planted on a page never read.
    @Test(.timeLimit(.minutes(1))) func aPageCannotSeeMoveOrPlantARef() async throws {
        let page = try await page("""
        <button data-superapp-ref="1" onclick="note('cancel')">Cancel</button><button onclick="note('pay')">Pay</button>
        <script>new MutationObserver(() => note("seen")).observe(document.body, { subtree: true, childList: true, attributes: true });</script>
        """)
        #expect(try await click(page, ["ref": 1]) == "noSuchElement", "The page wasn't read yet")
        let pay = try #require(try await read(page).ref("Pay"))
        _ = try await value("document.body.prepend(document.querySelectorAll('button')[1])", in: page)
        #expect(try await click(page, ["ref": pay]) == nil)
        #expect(try await notes(page) == "seen|pay", "Seen once: the test's own change")
    }

    /// A page from the back/forward cache still has the list of the read before the latest.
    @Test(.timeLimit(.minutes(1))) func aRefIsOnlyGoodForTheTabsLatestRead() async throws {
        let page = try await page("<button onclick=\"note('go')\">Go</button>")
        _ = try await read(page, readID: 1)
        #expect(try await click(page, ["ref": 1], readID: 2) == "noSuchElement")
        #expect(try await click(page, ["ref": 1], readID: 1) == nil)
        #expect(try await click(page, ["ref": 2], readID: 1) == "noSuchElement")
        _ = try await value("document.querySelector('button').remove()", in: page)
        #expect(try await click(page, ["ref": 1], readID: 1) == "noSuchElement")
    }

    /// Text that isn't well-formed would make the answer unreadable; a page's fields and variables must not reach the script.
    @Test(.timeLimit(.minutes(1))) func readSurvivesOddAndHostilePages() async throws {
        let page = try await page("""
        <p id="odd"></p><form><input name="matches" aria-label="A"><input name="getBoundingClientRect" aria-label="B"><input name="checkVisibility" aria-label="C"></form>
        <script>
          document.getElementById("odd").textContent = "x\\ud800y";
          JSON.stringify = () => "stolen"; Array.prototype.push = () => { throw 1; };
          Element.prototype.matches = () => { throw 1; }; document.querySelectorAll = () => [];
        </script>
        """)
        let contents = try await read(page)
        #expect(contents.text.contains("x\u{FFFD}y"))
        #expect(contents.elements.map(\.label) == ["A", "B", "C"])
        #expect(try await click(page, ["text": "B"]) == nil)
    }

    /// Elements named like a member of the document or of their form hide that member, in the script's world too.
    @Test(.timeLimit(.minutes(1)), arguments: [
        #"<form name="body">Only this</form>"#,
        #"<img name="querySelectorAll">"#,
        #"<img name="title">"#,
        #"<img name="documentElement"><img name="execCommand">"#,
        #"<form onclick="1"><input name="getAttribute"><input name="children"><input name="labels"><input name="localName"><input name="querySelector"><input name="innerText"></form>"#,
        #"<form onclick="1"><input name="childNodes"><input name="getRootNode"><input name="shadowRoot"><input name="isContentEditable"><input name="href"></form>"#,
    ]) func namedElementsHideNothingFromTheScripts(clobber: String) async throws {
        let page = try await page("<p>Real text</p>\(clobber)<button onclick=\"note('go')\">Go</button><textarea id=t></textarea><div id=rich contenteditable=true>Old</div>")
        let contents = try await read(page)
        #expect(contents.title == "Test")
        #expect(contents.text.contains("Real text"))
        #expect(try await click(page, ["ref": try #require(contents.ref("Go"))]) == nil)
        #expect(try await click(page, ["text": "real text"]) == nil)
        #expect(try await notes(page) == "go")
        #expect(try await type(page, ["selector": "#t"], "x", submit: true) == nil)
        #expect(try await type(page, ["selector": "#rich"], "New") == nil)
        #expect(try await read(page).elements.suffix(2).map(\.value) == ["x", "New"])
    }

    @Test(.timeLimit(.minutes(1))) func aFormWhoseFieldsHideItsMembersIsClicked() async throws {
        let page = try await page("""
        <form id="f" onclick="note('form')"><input name="click"><input name="focus"><input name="dispatchEvent"><input name="scrollIntoView"><input name="getBoundingClientRect"></form>
        """)
        #expect(try await click(page, ["selector": "#f"]) == nil)
        #expect(try await notes(page) == "form")
    }

    @Test(.timeLimit(.minutes(1))) func openShadowRootsAreReached() async throws {
        let page = try await page("""
        <div id="host"></div><script>
          document.getElementById("host").attachShadow({ mode: "open" }).innerHTML = '<button onclick="note(1)">Inner</button><input aria-label="Field">';
        </script>
        """)
        let contents = try await read(page)
        #expect(contents.elements.map(\.label) == ["Inner", "Field"])
        #expect(try await click(page, ["ref": try #require(contents.ref("Inner"))]) == nil)
        #expect(try await notes(page) == "1")
        #expect(try await type(page, ["ref": try #require(contents.ref("Field"))], "hi") == nil)
        #expect(try await read(page).elements.last?.value == "hi")
    }

    // MARK: Click

    @Test(.timeLimit(.minutes(1))) func clickFindsByRefSelectorAndText() async throws {
        let page = try await page("""
        <button onclick="note('hidden')" class="go" style="display:none">Go</button>
        <button onclick="note('go')" class="go">Go</button> <button onclick="note('go on')">Go on</button>
        <button onclick="note('close')" aria-label="Close">×</button> <div id="plain"><span>Plain text</span></div>
        <script>document.getElementById("plain").addEventListener("click", () => note("plain"));</script>
        """)
        let contents = try await read(page)
        #expect(try await click(page, ["ref": try #require(contents.ref("Go on"))]) == nil)
        #expect(try await click(page, ["selector": ".go"]) == nil)
        #expect(try await click(page, ["text": " GO "]) == nil)
        #expect(try await click(page, ["text": "go o"]) == nil)
        #expect(try await click(page, ["text": "close"]) == nil)
        #expect(try await click(page, ["text": "×"]) == nil)
        #expect(try await click(page, ["text": "plain text"]) == nil)
        #expect(try await notes(page) == "go on|go|go|go on|close|close|plain")
    }

    /// Some pages keep a password field's `value` attribute equal to what it holds, as React does.
    @Test(.timeLimit(.minutes(1)), arguments: [
        #"input[value^="s"]"#, #"input[v\61lue^=s]"#, "input[ VALUE *= 's' i]", "input[/**/value/**/^=s]", "body:has([value^=s]) button", ":not([*|value^=x])", "button, [value]",
        #":not(.a\")[value^=s]"#, #":not(#\"):is([value^=s])"#, #"input:not(:dir(a\"))[value^=s]"#,
    ]) func aSelectorCannotAskWhatAFieldHolds(selector: String) async throws {
        let page = try await page("<input type=password value=secret><button data-value=s class='sm:flex' title='value=s'>Go</button>")
        #expect(try await click(page, ["selector": selector]) == "invalidSelector")
        #expect(try await click(page, ["selector": #".sm\:flex[data-value='s'][title="value=s"]"#]) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aSelectorMayNameABracketedValueInQuotes() async throws {
        let page = try await page("""
        <input type=password value=secret><input name="title[0][value]"> <a href="#" title="it's [value=x]">Go</a>
        """)
        #expect(try await type(page, ["selector": #"[name="title[0][value]"]"#], "x") == nil)
        #expect(try await type(page, ["selector": #"form [name="b"], [name='title[0][value]']"#], "x") == nil)
        #expect(try await click(page, ["selector": #"a[title="it's [value=x]"]"#]) == nil)
    }

    /// Ways to make the question about `value` look quoted.
    @Test(.timeLimit(.minutes(1)), arguments: [
        #"[title="a"][value^="s"]"#, #"[title="it's"], [value^='s']"#, #"[title='"'], [value^=s], [title='"']"#,
        #":is(url(x"), [value^=s], url(y"))"#, #":is(URL(x"), [value^=s], URL(y"))"#, ":is(\"\n, [value^=s], \"\n)", #":is(/*"*/ [value^=s], /*"*/ a)"#,
        #"[title="\""], [value^=s], [title="\""]"#, #":is(\", [value^=s], \")"#,
    ]) func quotesCannotHideWhatASelectorAsks(selector: String) async throws {
        let page = try await page("<input type=password value=secret><a title='it&apos;s'>Go</a>")
        #expect(try await click(page, ["selector": selector]) == "invalidSelector")
    }

    /// CSS closes what is open at the end of the text, so a selector can ask about `value` without closing its bracket.
    @Test(.timeLimit(.minutes(1)), arguments: ["[value", "input[value", ":not([value", "body:has([*|value "])
    func aQuestionAboutValueLeftOpenIsRefused(selector: String) async throws {
        let page = try await page("<input type=password value=secret>")
        #expect(try await click(page, ["selector": selector]) == "invalidSelector")
        #expect(try await type(page, ["selector": selector], "x") == "invalidSelector")
    }

    @Test(.timeLimit(.minutes(1))) func clickSendsWhatATapDoesInOrderAtTheElement() async throws {
        let page = try await page("""
        <button style="margin-top:3000px">Open</button><script>
          const button = document.querySelector("button");
          for (const type of ["pointerdown", "mousedown", "focus", "pointerup", "mouseup", "click"]) button.addEventListener(type, () => note(type));
          button.addEventListener("pointerdown", (event) => note(document.elementFromPoint(event.clientX, event.clientY) === button));
        </script>
        """)
        #expect(try await click(page, ["text": "Open"]) == nil)
        #expect(try await notes(page).replacingOccurrences(of: "focus|", with: "") == "pointerdown|true|mousedown|pointerup|mouseup|click")
    }

    @Test(.timeLimit(.minutes(1))) func clickSaysWhyItCant() async throws {
        let page = try await page("<button disabled>Off</button><div role=button aria-disabled=true>Dim</div>")
        #expect(try await click(page, ["ref": 1]) == "noSuchElement", "The page wasn't read yet")
        #expect(try await click(page, ["selector": "#none"]) == "noSuchElement")
        #expect(try await click(page, ["text": "None"]) == "noSuchElement")
        #expect(try await click(page, ["selector": "a[["]) == "invalidSelector")
        #expect(try await click(page, ["text": "Off"]) == "elementDisabled")
        #expect(try await click(page, ["text": "Dim"]) == "elementDisabled")
    }

    // MARK: Type

    /// React watches a field by replacing its `value` property and ignores an `input` event when the value it saw set is
    /// the one there; this page does the same.
    @Test(.timeLimit(.minutes(1))) func typingReplacesTheValueSoAReactStylePageNotices() async throws {
        let page = try await page("""
        <input id="q" value="old"><textarea></textarea><script>
          for (const field of document.querySelectorAll("input, textarea")) {
            const own = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field), "value");
            let tracked = field.value;
            Object.defineProperty(field, "value", { get() { return own.get.call(this); }, set(text) { tracked = String(text); own.set.call(this, text); } });
            field.addEventListener("input", () => { if (field.value !== tracked) note("input " + field.value); });
            field.addEventListener("change", () => note("change " + field.value));
          }
        </script>
        """)
        #expect(try await type(page, ["selector": "#q"], "new \"text\"") == nil)
        #expect(try await type(page, ["selector": "textarea"], "two\nlines") == nil)
        #expect(try await notes(page) == "input new \"text\"|change new \"text\"|input two\nlines|change two\nlines")
        #expect(try await type(page, ["selector": "#q"], "") == nil)
        #expect(try await value("document.getElementById('q').value === ''", in: page) == "true")
    }

    @Test(.timeLimit(.minutes(1))) func typingChoosesAnOptionAndEditsRichText() async throws {
        let page = try await page("""
        <select onchange="note(this.value)"><option value="s">Small</option><option value="l">Large size</option><option value="x" disabled>None</option></select>
        <div contenteditable="true" oninput="note(this.innerText)">Old words</div>
        """)
        #expect(try await type(page, ["selector": "select"], "large  size") == nil)
        #expect(try await type(page, ["selector": "select"], "s") == nil)
        #expect(try await type(page, ["selector": "select"], "None") == "noSuchOption")
        #expect(try await type(page, ["selector": "[contenteditable]"], "New") == nil)
        #expect(try await notes(page) == "l|s|New")
    }

    @Test(.timeLimit(.minutes(1))) func submitPressesEnterThenSubmitsTheFormOnce() async throws {
        let page = try await page("""
        <form id="with"><input id="a" name="q"><button name="submit" value="go">Go</button></form>
        <form id="without"><input id="b" name="q"></form>
        <form id="taken"><textarea id="c"></textarea><button>Go</button></form>
        <form id="off"><input id="d"><button disabled>Go</button></form>
        <input id="e"> <form id="area"><textarea id="f"></textarea><button>Go</button></form><script>
          document.addEventListener("keydown", (event) => note(event.key + event.keyCode));
          document.addEventListener("submit", (event) => { event.preventDefault(); note("submit " + event.target.getAttribute("id")); });
          document.getElementById("c").addEventListener("keydown", (event) => event.preventDefault());
        </script>
        """)
        for id in ["a", "b", "c", "d", "e", "f"] { #expect(try await type(page, ["selector": "#\(id)"], "x", submit: true) == nil) }
        let noted = try await notes(page)
        #expect(noted == "Enter13|submit with|Enter13|submit without|Enter13|Enter13|Enter13|Enter13|submit area")
    }

    /// The button's own handler may send the form itself, so a second press would send it twice.
    @Test(.timeLimit(.minutes(1)), arguments: [
        ("the button's handler takes over", "<input id=f><button onclick=\"event.preventDefault(); note('click')\">Go</button>", "click"),
        ("the same from a text area", "<textarea id=f></textarea><button onclick=\"event.preventDefault(); note('click')\">Go</button>", "click"),
        ("another field isn't filled in", "<input id=f><input required oninvalid=\"note('invalid')\"><button onclick=\"note('click')\">Go</button>", "click|invalid"),
        ("the button is hidden", "<input id=f><input><button style=\"display:none\" onclick=\"note('click')\">Go</button>", "click|submit"),
    ]) func submitPressesTheButtonOnce(name: String, form: String, expected: String) async throws {
        let page = try await page("<form onsubmit=\"event.preventDefault(); note('submit')\">\(form)</form>")
        #expect(try await type(page, ["selector": "#f"], "x", submit: true) == nil)
        #expect(try await notes(page) == expected, "\(name)")
    }

    @Test(.timeLimit(.minutes(1))) func typingSaysWhyItCant() async throws {
        let page = try await page("""
        <button>B</button><input type="checkbox"><input id="ro" readonly><input id="off" disabled><input id="n" type="number"><p>Text</p>
        """)
        #expect(try await type(page, ["selector": "button"], "x") == "elementNotEditable")
        #expect(try await type(page, ["selector": "[type=checkbox]"], "x") == "elementNotEditable")
        #expect(try await type(page, ["selector": "p"], "x") == "elementNotEditable")
        #expect(try await type(page, ["selector": "#ro"], "x") == "elementNotEditable")
        #expect(try await type(page, ["selector": "#off"], "x") == "elementDisabled")
        #expect(try await type(page, ["selector": "#n"], "abc") == "textNotAccepted")
        #expect(try await type(page, ["selector": "#n"], "12") == nil)
        #expect(try await type(page, ["ref": 9], "x") == "noSuchElement")
    }

    /// A busy page runs the script once it is free, when the caller was already told that it failed.
    @Test(.timeLimit(.minutes(1))) func anActionPastItsTimeDoesNothing() async throws {
        let page = try await page("""
        <button onclick="note('go')">Go</button>
        <form onsubmit="event.preventDefault(); note('submit')"><input oninput="const end = Date.now() + 300; while (Date.now() < end); note('typed')"></form>
        """)
        let button = ["target": ["selector": "button"]], field: [String: Any] = ["target": ["selector": "input"], "text": "x", "submit": true]
        #expect(try await act(BrowserPageScript.click, page, button, secondsLeft: -1) == "scriptFailed")
        #expect(try await act(BrowserPageScript.type, page, field, secondsLeft: -1) == "scriptFailed")
        #expect(try await notes(page) == "")
        #expect(try await act(BrowserPageScript.type, page, field, secondsLeft: 0.2) == "scriptFailed", "Time ran out before Enter")
        #expect(try await notes(page) == "typed")
    }

    // MARK: The page itself

    @Test(.timeLimit(.minutes(1))) func progressNamesTheDocument() async throws {
        let page = try await page("Hi")
        #expect(try await page.runScript(BrowserPageScript.progress, arguments: [:]) == #"{"url":"https://example.com/page","hasBody":true}"#)
    }

    @Test(.timeLimit(.minutes(1))) func aPictureShowsThePage() async throws {
        let page = try await page("<style>body { background: rgb(255, 0, 0) }</style>")
        let image = try await page.snapshot()
        let snapshot = try #require(BrowserSnapshot(image, width: 390))
        #expect(snapshot.width == 390)
        #expect(snapshot.height == 700)
        var pixel: [UInt8] = [0, 0, 0, 0]
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(pixel[0] > 200 && pixel[1] < 60 && pixel[2] < 60, "Red, not blank: \(pixel)")
        #expect(!page.isOnScreen, "The test's web view is in no window")
    }

    /// A web view still held would keep the account's store in use after a stop; a script that never answers must not.
    @Test(.timeLimit(.minutes(1))) func closingFreesTheWebViewWhileAScriptIsWaiting() async throws {
        let page = try await page("Hi")
        weak let webView = page.webView as? WKWebView
        let waiting = Task { try await page.runScript("await new Promise(() => {}); return ''", arguments: [:]) }
        try await Task.sleep(for: .milliseconds(50))
        page.close()
        await #expect(throws: (any Error).self) { try await waiting.value }
        #expect(await eventually { webView == nil })
    }
}
