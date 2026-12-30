package cli_test

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal"
	"github.com/sifatulrabbi/ios-super-app/internal/terminal/cli"
)

// fakeApp records the call and answers with a fixed output.
type fakeApp struct {
	capability string
	input      string
	output     string
	err        error
	status     terminal.Status
}

func (a *fakeApp) Call(_ context.Context, capability string, input json.RawMessage) (json.RawMessage, error) {
	a.capability, a.input = capability, string(input)
	return json.RawMessage(a.output), a.err
}

func (a *fakeApp) Status(context.Context) (terminal.Status, error) { return a.status, a.err }

type result struct {
	code           int
	stdout, stderr string
}

func run(t *testing.T, app *fakeApp, home, stdin string, args ...string) result {
	t.Helper()
	var stdout, stderr bytes.Buffer
	code := cli.Run(t.Context(), args, cli.Env{
		App: app, Stdin: strings.NewReader(stdin), Stdout: &stdout, Stderr: &stderr, Home: home,
		Now: func() time.Time { return time.Date(2026, 12, 31, 4, 5, 6, 7e6, time.FixedZone("", 3600)) },
	})
	return result{code, stdout.String(), stderr.String()}
}

func TestCommandsSendTheContractsJSON(t *testing.T) {
	for _, test := range []struct {
		args       string // split at |
		capability string
		input      string
	}{
		{"browser|tabs", "browser.list-tabs.v1", `{}`},
		{"browser|open|https://example.com/a?b=1&c=2", "browser.open-url.v1", `{"url":"https://example.com/a?b=1&c=2"}`},
		{"browser|search|swift|actors", "browser.search.v1", `{"query":"swift actors"}`},
		{"browser|navigate|--tab|T1|https://example.com", "browser.navigate.v1", `{"tabID":"T1","url":"https://example.com"}`},
		{"browser|navigate|https://example.com|--tab=T1", "browser.navigate.v1", `{"tabID":"T1","url":"https://example.com"}`},
		{"browser|back", "browser.go-back.v1", `{}`},
		{"browser|read|--max|500", "browser.read-page.v1", `{"maxTextLength":500}`},
		{"browser|click|12", "browser.click.v1", `{"ref":12}`},
		{"browser|click|[12]|--tab|T1", "browser.click.v1", `{"ref":12,"tabID":"T1"}`},
		{"browser|click|--selector|a.more", "browser.click.v1", `{"selector":"a.more"}`},
		{"browser|click|--text|Sign in", "browser.click.v1", `{"text":"Sign in"}`},
		{"browser|type|3|hello|world|--submit", "browser.type-text.v1", `{"ref":3,"submit":true,"text":"hello world"}`},
		{"browser|type|--selector|#q|--submit|42", "browser.type-text.v1", `{"selector":"#q","submit":true,"text":"42"}`},
		{"browser|type|3|--|--submit", "browser.type-text.v1", `{"ref":3,"text":"--submit"}`},
		{"browser|type|3|", "browser.type-text.v1", `{"ref":3,"text":""}`},
		{"notes|create|buy|milk|--source|https://example.com", "notes.create-note.v1", `{"body":"buy milk","sourceURL":"https://example.com"}`},
		{"call|some.capability.v1", "some.capability.v1", `{}`},
		{`call|some.capability.v1|{"a":1}`, "some.capability.v1", `{"a":1}`},
		{"call|some.capability.v1|-", "some.capability.v1", `{"from":"stdin"}`},
	} {
		t.Run(test.args, func(t *testing.T) {
			app := &fakeApp{output: `{}`}
			got := run(t, app, t.TempDir(), `{"from":"stdin"}`, strings.Split(test.args, "|")...)
			var sent, want any
			if err := errors.Join(json.Unmarshal([]byte(app.input), &sent), json.Unmarshal([]byte(test.input), &want)); err != nil {
				t.Fatal(err)
			}
			if got.code != 0 || app.capability != test.capability || !reflect.DeepEqual(sent, want) {
				t.Fatalf("exit %d %s, sent %s %s", got.code, got.stderr, app.capability, app.input)
			}
		})
	}
}

func TestWrongCommandLinesSendNothing(t *testing.T) {
	for _, args := range []string{
		"", "nope", "browser", "browser|fly", "browser|open", "browser|open|example.com", "browser|open|https://a.b|https://c.d",
		"browser|search", "browser|read|--max|many", "browser|read|--max", "browser|read|extra", "browser|back|--nope",
		"browser|click", "browser|click|3|--text|x", "browser|click|Sign in", "browser|type|3", "browser|type|--selector|#q",
		"browser|type|name|x", "browser|type|3|x|--submit=no", "notes|create", "call", "call|x|{not json", "status|extra",
	} {
		t.Run(args, func(t *testing.T) {
			app := &fakeApp{output: `{}`}
			var split []string
			if args != "" {
				split = strings.Split(args, "|")
			}
			got := run(t, app, t.TempDir(), "", split...)
			if got.code != 2 || app.capability != "" || got.stdout != "" || !strings.HasPrefix(got.stderr, "error: usage: ") {
				t.Fatalf("got %+v, sent %q", got, app.capability)
			}
		})
	}
}

func TestReadableOutput(t *testing.T) {
	for name, test := range map[string]struct {
		args   string
		output string
		want   string
	}{
		"tabs": {
			"browser|tabs",
			`{"tabs":[{"tabID":"T1","title":"Example\n Domain","url":"https://example.com","selected":true},{"tabID":"T2","title":"","url":null,"selected":false}]}`,
			"* T1  Example Domain  https://example.com\n  T2  -  -\n",
		},
		"no tabs": {"browser|tabs", `{"tabs":[]}`, "No open tabs.\n"},
		"open":    {"browser|open|https://example.com", `{"tabID":"T1"}`, "tab: T1\n"},
		"summary": {"browser|back", `{"tabID":"T1","url":"https://example.com","title":"Example"}`, "title: Example\nurl: https://example.com\ntab: T1\n"},
		"note":    {"notes|create|x", `{"noteID":"N1"}`, "note: N1\n"},
		"read": {
			"browser|read",
			`{"tabID":"T1","url":"https://example.com","title":"Example","text":"Hello\nworld\n","textTruncated":true,"elements":[
				{"ref":1,"kind":"link","label":"More\n info","href":"https://example.com/more"},
				{"ref":2,"kind":"input","label":"Search","inputType":"search","value":"cats"},
				{"ref":3,"kind":"button","label":"","href":null,"value":null}]}`,
			"title: Example\nurl: https://example.com\ntab: T1\n\nHello\nworld\n" +
				"[the text is cut off here; read more with --max N, up to 200000]\n\nelements:\n" +
				"[1] link More info → https://example.com/more\n[2] input Search type=search value=\"cats\"\n[3] button\n",
		},
		"raw JSON": {"browser|back|--json", `{"tabID":"T1","extra":1}`, "{\"tabID\":\"T1\",\"extra\":1}\n"},
		"call":     {"call|x", `{"a":1}`, "{\"a\":1}\n"},
	} {
		t.Run(name, func(t *testing.T) {
			got := run(t, &fakeApp{output: test.output}, t.TempDir(), "", strings.Split(test.args, "|")...)
			if got.code != 0 || got.stdout != test.want || got.stderr != "" {
				t.Fatalf("got %+v\nwant %q", got, test.want)
			}
		})
	}
}

func TestStatus(t *testing.T) {
	connected := &fakeApp{status: terminal.Status{Connected: true, Capabilities: []string{"a.v1", "b.v1"}}}
	if got := run(t, connected, "", "", "status"); got.code != 0 || got.stdout != "connected: yes\ncapabilities:\n  a.v1\n  b.v1\n" {
		t.Fatalf("got %+v", got)
	}
	if got := run(t, connected, "", "", "status", "--json"); got.stdout != "{\"connected\":true,\"capabilities\":[\"a.v1\",\"b.v1\"]}\n" {
		t.Fatalf("got %+v", got)
	}
	if got := run(t, &fakeApp{}, "", "", "status"); got.code != 0 || !strings.HasPrefix(got.stdout, "connected: no\n") {
		t.Fatalf("got %+v", got)
	}
}

func TestAFailedCallPrintsItsCodeAndExits1(t *testing.T) {
	app := &fakeApp{err: &terminal.Error{Code: "failed", Message: "noSuchElement"}}
	for _, args := range [][]string{{"browser", "click", "9"}, {"browser", "click", "9", "--json"}, {"call", "x"}, {"status"}} {
		if got := run(t, app, "", "", args...); got.code != 1 || got.stdout != "" || got.stderr != "error: failed: noSuchElement\n" {
			t.Fatalf("%v: got %+v", args, got)
		}
	}
}

func TestScreenshotSavesTheImageAndPrintsWhere(t *testing.T) {
	home := t.TempDir()
	app := &fakeApp{output: `{"tabID":"T1","mimeType":"image/jpeg","width":750,"height":1334,"data":"` + base64.StdEncoding.EncodeToString([]byte("jpeg bytes")) + `"}`}
	path := filepath.Join(home, ".superapp", "screenshots", "20261231T030506.007Z.jpg")
	if got := run(t, app, home, "", "browser", "screenshot", "--width", "750"); got.code != 0 || got.stdout != path+"\n750x1334 pixels\n" {
		t.Fatalf("got %+v", got)
	}
	if app.input != `{"width":750}` {
		t.Fatalf("sent %s", app.input)
	}
	if data, err := os.ReadFile(path); err != nil || string(data) != "jpeg bytes" {
		t.Fatalf("file has %q, %v", data, err)
	}

	chosen := filepath.Join(home, "shots", "page.jpg")
	if got := run(t, app, home, "", "browser", "screenshot", "--out", chosen); got.code != 0 || !strings.HasPrefix(got.stdout, chosen+"\n") {
		t.Fatalf("got %+v", got)
	}
	if app.input != `{}` {
		t.Fatalf("--out was sent to the app: %s", app.input)
	}
	if _, err := os.Stat(chosen); err != nil {
		t.Fatal(err)
	}

	app.output = `{"width":1,"height":1,"data":"%%%"}`
	if got := run(t, app, home, "", "browser", "screenshot"); got.code != 1 || !strings.HasPrefix(got.stderr, "error: unexpected_output: ") {
		t.Fatalf("got %+v", got)
	}
}

func TestHelpListsEveryCommand(t *testing.T) {
	for _, args := range [][]string{{"help"}, {"--help"}, {"-h"}, {"browser", "click", "--help"}} {
		got := run(t, &fakeApp{}, "", "", args...)
		for _, command := range []string{"status", "tabs", "open", "search", "navigate", "back", "read", "screenshot", "click", "type", "notes create", "call"} {
			if got.code != 0 || !strings.Contains(got.stdout, "superapp "+command) && !strings.Contains(got.stdout, "superapp browser "+command) {
				t.Fatalf("%v: no %q in the help", args, command)
			}
		}
	}
}
