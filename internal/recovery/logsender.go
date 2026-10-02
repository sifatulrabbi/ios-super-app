package recovery

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sync"
)

// LogSender is the development EmailSender: it prints the code to the server console instead of
// sending email. It cannot be built outside development, and it never prints the address.
type LogSender struct {
	mu sync.Mutex
	w  io.Writer
}

func NewLogSender(w io.Writer, development bool) (*LogSender, error) {
	if !development {
		return nil, errors.New("recovery: the log email sender is only allowed in development")
	}
	return &LogSender{w: w}, nil
}

func (s *LogSender) SendRecoveryCode(_ context.Context, _, code string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.w == nil {
		return errors.New("recovery: log sender has no output")
	}
	_, err := fmt.Fprintf(s.w, "DEVELOPMENT ONLY: Forgot PIN code %s\n", code)
	return err
}
