package cli

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal"
)

type tab struct {
	TabID    string  `json:"tabID"`
	Title    string  `json:"title"`
	URL      *string `json:"url"`
	Selected bool    `json:"selected"`
}

type element struct {
	Ref       int     `json:"ref"`
	Kind      string  `json:"kind"`
	Label     string  `json:"label"`
	Href      string  `json:"href"`
	InputType string  `json:"inputType"`
	Value     *string `json:"value"`
}

type page struct {
	tab
	Text          string    `json:"text"`
	TextTruncated bool      `json:"textTruncated"`
	Elements      []element `json:"elements"`
}

type screenshot struct {
	Width  int    `json:"width"`
	Height int    `json:"height"`
	Data   string `json:"data"`
}

func printJSON(env Env, output json.RawMessage) error {
	_, err := fmt.Fprintf(env.Stdout, "%s\n", output)
	return err
}

func decode(output json.RawMessage, into any) error {
	if err := json.Unmarshal(output, into); err != nil {
		return &terminal.Error{Code: "unexpected_output", Message: "the app's answer has a shape this command does not know; try --json"}
	}
	return nil
}

func showStatus(env Env, status terminal.Status) error {
	if !status.Connected {
		_, err := fmt.Fprintln(env.Stdout, "connected: no\nOpen the Terminal module in the app to connect it.")
		return err
	}
	var out strings.Builder
	out.WriteString("connected: yes\ncapabilities:\n")
	for _, capability := range status.Capabilities {
		fmt.Fprintf(&out, "  %s\n", capability)
	}
	_, err := fmt.Fprint(env.Stdout, out.String())
	return err
}

func showTabs(env Env, _ arguments, output json.RawMessage) error {
	var answer struct {
		Tabs []tab `json:"tabs"`
	}
	if err := decode(output, &answer); err != nil {
		return err
	}
	if len(answer.Tabs) == 0 {
		_, err := fmt.Fprintln(env.Stdout, "No open tabs.")
		return err
	}
	var out strings.Builder
	for _, t := range answer.Tabs {
		mark := " "
		if t.Selected {
			mark = "*"
		}
		fmt.Fprintf(&out, "%s %s  %s  %s\n", mark, t.TabID, orDash(oneLine(t.Title)), urlOrDash(t.URL))
	}
	_, err := fmt.Fprint(env.Stdout, out.String())
	return err
}

// showSummary prints whichever of title, url and tab the answer has.
func showSummary(env Env, _ arguments, output json.RawMessage) error {
	var t tab
	if err := decode(output, &t); err != nil {
		return err
	}
	_, err := fmt.Fprint(env.Stdout, summary(t))
	return err
}

func summary(t tab) string {
	var out strings.Builder
	if t.Title != "" {
		fmt.Fprintf(&out, "title: %s\n", oneLine(t.Title))
	}
	if t.URL != nil {
		fmt.Fprintf(&out, "url: %s\n", *t.URL)
	}
	fmt.Fprintf(&out, "tab: %s\n", t.TabID)
	return out.String()
}

func showPage(env Env, _ arguments, output json.RawMessage) error {
	var p page
	if err := decode(output, &p); err != nil {
		return err
	}
	var out strings.Builder
	fmt.Fprintf(&out, "title: %s\nurl: %s\ntab: %s\n\n%s\n", orDash(oneLine(p.Title)), urlOrDash(p.URL), p.TabID, strings.TrimSpace(p.Text))
	if p.TextTruncated {
		out.WriteString("[the text is cut off here; read more with --max N, up to 200000]\n")
	}
	out.WriteString("\nelements:\n")
	if len(p.Elements) == 0 {
		out.WriteString("(none)\n")
	}
	for _, e := range p.Elements {
		out.WriteString(elementLine(e))
	}
	_, err := fmt.Fprint(env.Stdout, out.String())
	return err
}

// elementLine is "[ref] kind label → href", with an input's type and value in between.
func elementLine(e element) string {
	line := fmt.Sprintf("[%d] %s", e.Ref, e.Kind)
	if label := oneLine(e.Label); label != "" {
		line += " " + label
	}
	if e.InputType != "" {
		line += " type=" + e.InputType
	}
	if e.Value != nil && *e.Value != "" {
		line += fmt.Sprintf(" value=%q", *e.Value)
	}
	if e.Href != "" {
		line += " → " + e.Href
	}
	return line + "\n"
}

func saveScreenshot(env Env, a arguments, output json.RawMessage) error {
	var shot screenshot
	if err := decode(output, &shot); err != nil {
		return err
	}
	image, err := base64.StdEncoding.DecodeString(shot.Data)
	if err != nil || len(image) == 0 {
		return &terminal.Error{Code: "unexpected_output", Message: "the app's answer has no readable image"}
	}
	path := a.flags["out"]
	if path == "" {
		path = filepath.Join(env.Home, ".superapp", "screenshots", env.Now().UTC().Format("20060102T150405.000Z")+".jpg")
	}
	if path, err = filepath.Abs(path); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return fileError(err)
	}
	if err := os.WriteFile(path, image, 0o600); err != nil {
		return fileError(err)
	}
	_, err = fmt.Fprintf(env.Stdout, "%s\n%dx%d pixels\n", path, shot.Width, shot.Height)
	return err
}

func fileError(err error) error {
	return &terminal.Error{Code: "file", Message: err.Error()}
}

func showNote(env Env, _ arguments, output json.RawMessage) error {
	var note struct {
		NoteID string `json:"noteID"`
	}
	if err := decode(output, &note); err != nil {
		return err
	}
	_, err := fmt.Fprintf(env.Stdout, "note: %s\n", note.NoteID)
	return err
}

// oneLine keeps labels and titles from breaking the line-based output.
func oneLine(s string) string { return strings.Join(strings.Fields(s), " ") }

func orDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

func urlOrDash(url *string) string {
	if url == nil {
		return "-"
	}
	return orDash(*url)
}
