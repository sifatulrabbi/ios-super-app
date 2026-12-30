package cli

import (
	"fmt"
	"strconv"
	"strings"
)

// flagKind says whether a flag takes a value.
type flagKind int

const (
	boolFlag flagKind = iota
	stringFlag
	intFlag
)

// arguments are the parsed flags and what is left. Go's flag package stops at the first positional argument;
// here flags work anywhere, since that is how the usage reads and how people and agents type.
type arguments struct {
	flags       map[string]string
	positionals []string
}

// parseArgs takes "--name value" and "--name=value". Everything after "--" is positional, and so is a single
// "-" or a word like "-5".
func parseArgs(args []string, known map[string]flagKind) (arguments, error) {
	parsed := arguments{flags: map[string]string{}}
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			parsed.positionals = append(parsed.positionals, args[i+1:]...)
			break
		}
		if !strings.HasPrefix(arg, "--") {
			parsed.positionals = append(parsed.positionals, arg)
			continue
		}
		name, value, hasValue := strings.Cut(strings.TrimPrefix(arg, "--"), "=")
		kind, ok := known[name]
		if !ok {
			return parsed, usageErrorf("unknown flag --%s (put -- before text that starts with --)", name)
		}
		if kind == boolFlag {
			if hasValue {
				return parsed, usageErrorf("--%s takes no value", name)
			}
			parsed.flags[name] = "true"
			continue
		}
		if !hasValue {
			if i+1 == len(args) {
				return parsed, usageErrorf("--%s needs a value", name)
			}
			i++
			value = args[i]
		}
		if kind == intFlag {
			if _, err := strconv.Atoi(value); err != nil {
				return parsed, usageErrorf("--%s needs a whole number, not %q", name, value)
			}
		}
		parsed.flags[name] = value
	}
	return parsed, nil
}

func (a arguments) has(name string) bool {
	_, ok := a.flags[name]
	return ok
}

// text joins the positionals, so unquoted text works.
func (a arguments) text() string { return strings.Join(a.positionals, " ") }

// usageError is a mistake in the command line: nothing was sent to the app.
type usageError struct{ message string }

func (e *usageError) Error() string { return e.message }

func usageErrorf(format string, args ...any) error {
	return &usageError{message: fmt.Sprintf(format, args...)}
}
