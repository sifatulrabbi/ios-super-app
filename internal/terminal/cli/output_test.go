package cli_test

import (
	"os"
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
