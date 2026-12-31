// Package ptyproc runs a command on a real pseudo-terminal.
package ptyproc

import (
	"errors"
	"io"
	"os"
	"os/exec"
	"syscall"
	"time"

	"github.com/creack/pty"
	"golang.org/x/sys/unix"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal/host"
)

const (
	// A background job can hold the terminal open after the command exits; its output is cut off after this.
	drainTime = 500 * time.Millisecond
	// How long a command may take to leave after the hangup.
	hangupTime = 2 * time.Second
)

// Command is what to run. Env is the complete environment.
type Command struct {
	Args []string
	Dir  string
	Env  []string
}

type process struct {
	cmd    *exec.Cmd
	tty    *os.File
	exited chan struct{}
	code   int
}

// Start runs the command on a new pseudo-terminal of the given size.
func (c Command) Start(size host.Size) (host.Process, error) {
	if len(c.Args) == 0 {
		return nil, errors.New("no command to run")
	}
	cmd := exec.Command(c.Args[0], c.Args[1:]...)
	cmd.Dir, cmd.Env = c.Dir, c.Env
	started, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: size.Cols, Rows: size.Rows})
	if err != nil {
		return nil, err
	}
	tty, err := pollable(started)
	if err != nil {
		_ = started.Close()
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		return nil, err
	}
	p := &process{cmd: cmd, tty: tty, exited: make(chan struct{})}
	go func() {
		_ = cmd.Wait()
		p.code = exitCode(cmd.ProcessState)
		close(p.exited)
		time.Sleep(drainTime)
		_ = tty.Close()
	}()
	return p, nil
}

// pollable moves the terminal to a non-blocking file. creack/pty leaves its file in blocking mode, where Close
// cannot interrupt a Read that waits for output.
func pollable(blocking *os.File) (*os.File, error) {
	fd, err := unix.FcntlInt(blocking.Fd(), unix.F_DUPFD_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	if err := unix.SetNonblock(fd, true); err != nil {
		_ = unix.Close(fd)
		return nil, err
	}
	return os.NewFile(uintptr(fd), blocking.Name()), blocking.Close()
}

func (p *process) Read(b []byte) (int, error) {
	n, err := p.tty.Read(b)
	// Linux reports EIO when the last program on the terminal is gone.
	if errors.Is(err, syscall.EIO) || errors.Is(err, os.ErrClosed) {
		err = io.EOF
	}
	return n, err
}

func (p *process) Write(b []byte) (int, error) { return p.tty.Write(b) }

// Resize goes through SyscallConn, which keeps the descriptor valid while a Close runs beside it.
func (p *process) Resize(size host.Size) error {
	conn, err := p.tty.SyscallConn()
	if err != nil {
		return err
	}
	var resizeErr error
	err = conn.Control(func(fd uintptr) {
		resizeErr = unix.IoctlSetWinsize(int(fd), unix.TIOCSWINSZ, &unix.Winsize{Col: size.Cols, Row: size.Rows})
	})
	return errors.Join(err, resizeErr)
}

func (p *process) Wait() int {
	<-p.exited
	return p.code
}

// Close hangs up like a closed terminal window and waits for the command to leave. A tmux client detaches; its
// session keeps running.
func (p *process) Close() error {
	_ = p.cmd.Process.Signal(syscall.SIGHUP)
	_ = p.tty.Close()
	select {
	case <-p.exited:
	case <-time.After(hangupTime):
		_ = p.cmd.Process.Kill()
		<-p.exited
	}
	return nil
}

// exitCode follows the shell's convention of 128 plus the signal for a killed command.
func exitCode(state *os.ProcessState) int {
	if status, ok := state.Sys().(syscall.WaitStatus); ok && status.Signaled() {
		return 128 + int(status.Signal())
	}
	return state.ExitCode()
}
