// Package terminal holds the few types that the terminal host's parts share: the WebSocket side that talks to
// the app (host), the Unix-socket API inside the container (bridge) and the superapp command line (cli).
package terminal

import (
	"bytes"
	"encoding/json"
	"errors"
)

// ErrNotConnected means no app is connected, or it disconnected before it answered.
var ErrNotConnected = errors.New("no app is connected")

// Error is a failure with a code a caller can act on. The app's own codes (not_allowed, unavailable,
// invalid_input, failed) pass through unchanged.
type Error struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *Error) Error() string { return e.Code + ": " + e.Message }

// EncodeJSON is json.Marshal without HTML escaping. Page text and URLs stay readable, and a message keeps its size:
// escaped, every &, < and > takes six bytes.
func EncodeJSON(value any) (json.RawMessage, error) {
	var out bytes.Buffer
	encoder := json.NewEncoder(&out)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(value); err != nil {
		return nil, err
	}
	return bytes.TrimSpace(out.Bytes()), nil
}

// Status says whether an app is connected and what its last hello allows. Capabilities is never nil.
type Status struct {
	Connected    bool     `json:"connected"`
	Capabilities []string `json:"capabilities"`
}
