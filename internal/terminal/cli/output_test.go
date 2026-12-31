package cli_test

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"unicode"
)

func TestScreenshotWithJSONPrintsTheFilesPathInPlaceOfTheImage(t *testing.T) {
	out := filepath.Join(t.TempDir(), "x.jpg")
	app := &fakeApp{output: `{"width":1,"height":1,"data":"aGVsbG8="}`}
	got := run(t, app, t.TempDir(), "", "browser", "screenshot", "--json", "--out", out)
	data, err := os.ReadFile(out)
	if got.code != 0 || err != nil || string(data) != "hello" {
		t.Fatalf("exit %d %s: %v, stdout %q", got.code, got.stderr, err, got.stdout)
	}
	if want := `{"height":1,"path":"` + out + `","width":1}` + "\n"; got.stdout != want {
		t.Fatalf("printed %q, want the path in place of the image: %q", got.stdout, want)
	}
}

func TestReadableOutputHasNoControlCharacters(t *testing.T) {
	const bad = `\u001b]0;x\u0007\u009b2J\u007f`
	for args, output := range map[string]string{
		"browser|read": `{"tabID":"T1","title":"t` + bad + `","url":"https://a.b/` + bad + `","text":"line one\n\tline two` + bad + `","elements":[{"ref":1,"kind":"link","label":"l` + bad + `","href":"https://a.b/` + bad + `","inputType":"i` + bad + `","value":"v` + bad + `"}]}`,
		"browser|tabs": `{"tabs":[{"tabID":"T1","title":"t` + bad + `","url":"https://a.b/` + bad + `"}]}`,
		"browser|back": `{"tabID":"T1","title":"t` + bad + `","url":"https://a.b/` + bad + `"}`,
	} {
		t.Run(args, func(t *testing.T) {
			got := run(t, &fakeApp{output: output}, t.TempDir(), "", strings.Split(args, "|")...)
			for _, r := range got.stdout {
				if unicode.IsControl(r) && r != '\n' && r != '\t' {
					t.Fatalf("control character %U in %q", r, got.stdout)
				}
			}
			if args == "browser|read" && !strings.Contains(got.stdout, "line one\n\tline two") {
				t.Fatalf("lost the page's line breaks or tabs: %q", got.stdout)
			}
		})
	}
}

func TestScreenshotWithJSONDoesNotEscapeTheURLOrPath(t *testing.T) {
	out := filepath.Join(t.TempDir(), "a&b.jpg")
	app := &fakeApp{output: `{"url":"https://a.b/?a=1&b=<2>","width":1,"height":1,"data":"aGVsbG8="}`}
	got := run(t, app, t.TempDir(), "", "browser", "screenshot", "--json", "--out", out)
	if got.code != 0 || !strings.Contains(got.stdout, `"https://a.b/?a=1&b=<2>"`) || !strings.Contains(got.stdout, `"`+out+`"`) {
		t.Fatalf("exit %d %s, printed %q", got.code, got.stderr, got.stdout)
	}
}

func TestAScreenshotOfAnUnknownShapeDoesNotSuggestJSON(t *testing.T) {
	app := &fakeApp{output: `{"width":1.5,"height":1,"data":"aGVsbG8="}`}
	for _, args := range [][]string{{"browser", "screenshot"}, {"browser", "screenshot", "--json"}} {
		got := run(t, app, t.TempDir(), "", args...)
		if got.code != 1 || !strings.HasPrefix(got.stderr, "error: unexpected_output: ") || strings.Contains(got.stderr, "--json") {
			t.Fatalf("%v: got %+v", args, got)
		}
	}
}

// Runs the command the error suggests, with "superapp" standing in for the real one.
func TestTheUnreadableScreenshotHintShowsWhatIsWrong(t *testing.T) {
	image := strings.Repeat("aGVsbG8/", 1000)
	for name, output := range map[string]string{
		"the image comes first":   `{"data":"` + image + `","width":1.5}`,
		"the image has a new key": `{"picture":"` + image + `","width":1.5}`,
	} {
		t.Run(name, func(t *testing.T) {
			got := run(t, &fakeApp{output: output}, t.TempDir(), "", "browser", "screenshot")
			_, hint, ok := strings.Cut(strings.TrimSpace(got.stderr), "look at it with: ")
			if !ok {
				t.Fatalf("no hint in %q", got.stderr)
			}
			shell := exec.Command("sh", "-c", `superapp() { printf '%s\n' "$ANSWER"; }; `+hint)
			shell.Env = append(os.Environ(), "ANSWER="+output)
			shown, err := shell.CombinedOutput()
			if err != nil || !strings.Contains(string(shown), "1.5") || len(shown) > 1000 {
				t.Fatalf("%q: %v, shows %d bytes: %.600s", hint, err, len(shown), shown)
			}
		})
	}
}
