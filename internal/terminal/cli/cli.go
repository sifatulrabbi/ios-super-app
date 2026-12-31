// Package cli is the superapp command: it turns friendly subcommands into capability calls and prints the
// answers as short text that a person or an agent can read.
package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal"
)

const usage = `superapp controls the iPhone app that is connected to this terminal.

Usage:
  superapp status                                   Is an app connected, and what does it allow?
  superapp browser tabs                             List the open tabs (* marks the selected one).
  superapp browser open <url>                       Open a URL in a new tab.
  superapp browser search <query...>                Search the web in a new tab.
  superapp browser navigate [--tab ID] <url>        Load a URL in an existing tab.
  superapp browser back [--tab ID]                  Go back one page.
  superapp browser read [--tab ID] [--max N]        Print the page's text and its elements as "[ref] kind label".
                                                    N is the most characters of text: 20000 by default, up to 200000.
  superapp browser screenshot [--tab ID] [--width N] [--out PATH]
                                                    Save the visible page as a .jpg and print its path and size.
                                                    N is the width in pixels: 750 by default, 200 to 1600.
  superapp browser click [--tab ID] (<ref> | --selector CSS | --text TEXT)
  superapp browser type [--tab ID] (<ref> | --selector CSS) [--submit] <text...>
                                                    Fill in a field; --submit also presses Enter.
  superapp notes create <text...> [--source URL]    Save a note in the app.
  superapp call <capability-id> [<json>|-]          Call any capability; - reads the JSON from stdin.

Without --tab, browser commands use the selected tab. A <ref> comes from the latest "read" of that tab.
A call carries at most 64 KiB. Split a longer note into several; "type" replaces the field's text, so it cannot be split.
--json prints the raw JSON answer instead; for a screenshot it has the saved file's path in place of the image.
Put -- before text that starts with --.
Failures print "error: <code>: <message>" on stderr and exit 1; a wrong command line exits 2.
`

// App is the bridge to the connected app.
type App interface {
	Call(ctx context.Context, capability string, input json.RawMessage) (json.RawMessage, error)
	Status(ctx context.Context) (terminal.Status, error)
}

// Env is everything the command touches outside itself.
type Env struct {
	App    App
	Stdin  io.Reader
	Stdout io.Writer
	Stderr io.Writer
	Home   string
	Now    func() time.Time
}

// command is one capability subcommand. input builds the call's JSON from the arguments; accept, if set, changes
// the answer before it is printed; show prints it.
type command struct {
	capability string
	flags      map[string]flagKind
	input      func(arguments) (map[string]any, error)
	accept     func(Env, arguments, json.RawMessage) (json.RawMessage, error)
	show       func(Env, json.RawMessage) error
}

var commands = map[string]command{
	"browser tabs": {
		capability: "browser.list-tabs.v1",
		input:      noArguments,
		show:       showTabs,
	},
	"browser open": {
		capability: "browser.open-url.v1",
		input:      urlInput,
		show:       showSummary,
	},
	"browser search": {
		capability: "browser.search.v1",
		input: func(a arguments) (map[string]any, error) {
			if a.text() == "" {
				return nil, usageErrorf("search needs a query")
			}
			return map[string]any{"query": a.text()}, nil
		},
		show: showSummary,
	},
	"browser navigate": {
		capability: "browser.navigate.v1",
		flags:      map[string]flagKind{"tab": stringFlag},
		input:      urlInput,
		show:       showSummary,
	},
	"browser back": {
		capability: "browser.go-back.v1",
		flags:      map[string]flagKind{"tab": stringFlag},
		input:      noArguments,
		show:       showSummary,
	},
	"browser read": {
		capability: "browser.read-page.v1",
		flags:      map[string]flagKind{"tab": stringFlag, "max": intFlag},
		input:      noArguments,
		show:       showPage,
	},
	"browser screenshot": {
		capability: "browser.screenshot.v1",
		flags:      map[string]flagKind{"tab": stringFlag, "width": intFlag, "out": stringFlag},
		input:      noArguments,
		accept:     saveScreenshot,
		show:       showScreenshot,
	},
	"browser click": {
		capability: "browser.click.v1",
		flags:      map[string]flagKind{"tab": stringFlag, "selector": stringFlag, "text": stringFlag},
		input:      clickInput,
		show:       showSummary,
	},
	"browser type": {
		capability: "browser.type-text.v1",
		flags:      map[string]flagKind{"tab": stringFlag, "selector": stringFlag, "submit": boolFlag},
		input:      typeInput,
		show:       showSummary,
	},
	"notes create": {
		capability: "notes.create-note.v1",
		flags:      map[string]flagKind{"source": stringFlag},
		input: func(a arguments) (map[string]any, error) {
			if a.text() == "" {
				return nil, usageErrorf("create needs the note's text")
			}
			return map[string]any{"body": a.text()}, nil
		},
		show: showNote,
	},
}

// inputNames maps the flags that go straight into the call to their JSON names.
var inputNames = map[string]string{
	"tab": "tabID", "max": "maxTextLength", "width": "width", "selector": "selector", "source": "sourceURL",
}

// Run executes one command line and returns the exit code: 0, 1 for a failed call, 2 for a wrong command line.
func Run(ctx context.Context, args []string, env Env) int {
	err := run(ctx, args, env)
	if err == nil {
		return 0
	}
	var wrongUsage *usageError
	if errors.As(err, &wrongUsage) {
		fmt.Fprintf(env.Stderr, "error: usage: %s\nRun \"superapp help\" for the commands.\n", err)
		return 2
	}
	// A *terminal.Error already reads "<code>: <message>".
	var callError *terminal.Error
	if !errors.As(err, &callError) {
		err = fmt.Errorf("internal: %w", err)
	}
	fmt.Fprintf(env.Stderr, "error: %s\n", withoutControls(err.Error()))
	return 1
}

func run(ctx context.Context, args []string, env Env) error {
	if len(args) == 0 {
		return usageErrorf("no command given")
	}
	for _, arg := range args {
		if arg == "--" {
			break
		}
		if arg == "--help" {
			args = []string{"help"}
			break
		}
	}
	switch args[0] {
	case "help", "-h":
		_, err := io.WriteString(env.Stdout, usage)
		return err
	case "status":
		return runStatus(ctx, args[1:], env)
	case "call":
		return runCall(ctx, args[1:], env)
	}
	if len(args) == 1 {
		return usageErrorf("unknown or incomplete command %q", args[0])
	}
	name := args[0] + " " + args[1]
	cmd, ok := commands[name]
	if !ok {
		return usageErrorf("unknown command %q", name)
	}
	return cmd.run(ctx, args[2:], env)
}

func (c command) run(ctx context.Context, args []string, env Env) error {
	known := map[string]flagKind{"json": boolFlag}
	for name, kind := range c.flags {
		known[name] = kind
	}
	parsed, err := parseArgs(args, known)
	if err != nil {
		return err
	}
	fields, err := c.input(parsed)
	if err != nil {
		return err
	}
	for flag, name := range inputNames {
		if value, ok := parsed.flags[flag]; ok {
			fields[name] = value
			if known[flag] == intFlag {
				fields[name], _ = strconv.Atoi(value) // parseArgs checked it
			}
		}
	}
	input, err := terminal.EncodeJSON(fields)
	if err != nil {
		return err
	}
	output, err := env.App.Call(ctx, c.capability, input)
	if err != nil {
		return err
	}
	if c.accept != nil {
		if output, err = c.accept(env, parsed, output); err != nil {
			return err
		}
	}
	if parsed.has("json") {
		return printJSON(env, output)
	}
	return c.show(env, output)
}

func runStatus(ctx context.Context, args []string, env Env) error {
	parsed, err := parseArgs(args, map[string]flagKind{"json": boolFlag})
	if err != nil {
		return err
	}
	if len(parsed.positionals) != 0 {
		return usageErrorf("status takes no arguments")
	}
	status, err := env.App.Status(ctx)
	if err != nil {
		return err
	}
	if parsed.has("json") {
		data, err := terminal.EncodeJSON(status)
		if err != nil {
			return err
		}
		return printJSON(env, data)
	}
	return showStatus(env, status)
}

func runCall(ctx context.Context, args []string, env Env) error {
	parsed, err := parseArgs(args, map[string]flagKind{"json": boolFlag})
	if err != nil {
		return err
	}
	if len(parsed.positionals) == 0 {
		return usageErrorf("call needs a capability ID")
	}
	input := []byte("{}")
	if rest := parsed.positionals[1:]; len(rest) == 1 && rest[0] == "-" {
		if input, err = io.ReadAll(env.Stdin); err != nil {
			return err
		}
	} else if len(rest) > 0 {
		input = []byte(strings.Join(rest, " "))
	}
	if !json.Valid(input) {
		return usageErrorf("the input is not valid JSON; quote it, like '{\"url\":\"https://example.com\"}'")
	}
	output, err := env.App.Call(ctx, parsed.positionals[0], input)
	if err != nil {
		return err
	}
	return printJSON(env, output)
}

func noArguments(a arguments) (map[string]any, error) {
	if len(a.positionals) != 0 {
		return nil, usageErrorf("unexpected argument %q", a.positionals[0])
	}
	return map[string]any{}, nil
}

func urlInput(a arguments) (map[string]any, error) {
	if len(a.positionals) != 1 {
		return nil, usageErrorf("exactly one url is needed")
	}
	url := a.positionals[0]
	if lower := strings.ToLower(url); !strings.HasPrefix(lower, "http://") && !strings.HasPrefix(lower, "https://") {
		return nil, usageErrorf("the url must start with http:// or https://, not %q", url)
	}
	return map[string]any{"url": url}, nil
}

func clickInput(a arguments) (map[string]any, error) {
	fields := map[string]any{}
	targets := len(a.positionals)
	for _, name := range []string{"selector", "text"} {
		if a.has(name) {
			targets++
		}
	}
	if targets != 1 {
		return nil, usageErrorf("click needs exactly one of <ref>, --selector CSS or --text TEXT")
	}
	if a.has("text") {
		fields["text"] = a.flags["text"]
	}
	if len(a.positionals) == 1 {
		ref, err := parseRef(a.positionals[0])
		if err != nil {
			return nil, err
		}
		fields["ref"] = ref
	}
	return fields, nil
}

func typeInput(a arguments) (map[string]any, error) {
	fields := map[string]any{}
	words := a.positionals
	if !a.has("selector") {
		if len(words) == 0 {
			return nil, usageErrorf("type needs a <ref> or --selector CSS, then the text")
		}
		ref, err := parseRef(words[0])
		if err != nil {
			return nil, err
		}
		fields["ref"] = ref
		words = words[1:]
	}
	if len(words) == 0 {
		return nil, usageErrorf("type needs the text; use \"\" to clear the field")
	}
	fields["text"] = strings.Join(words, " ")
	if a.has("submit") {
		fields["submit"] = true
	}
	return fields, nil
}

func parseRef(value string) (int, error) {
	ref, err := strconv.Atoi(strings.Trim(value, "[]")) // read prints refs as [12]
	if err != nil {
		return 0, usageErrorf("%q is not a ref number from \"superapp browser read\"", value)
	}
	return ref, nil
}
