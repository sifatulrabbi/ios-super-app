package host

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"

	"github.com/sifatulrabbi/ios-super-app/internal/terminal"
)

// clientMessage is any text frame from the app; type says which fields matter.
type clientMessage struct {
	Type string `json:"type"`

	Capabilities []string `json:"capabilities"` // hello

	Cols int `json:"cols"` // resize
	Rows int `json:"rows"`

	ID     string          `json:"id"` // result
	Output json.RawMessage `json:"output"`
	Error  *terminal.Error `json:"error"`
}

type callMessage struct {
	Type       string          `json:"type"`
	ID         string          `json:"id"`
	Capability string          `json:"capability"`
	Input      json.RawMessage `json:"input"`
}

type exitMessage struct {
	Type string `json:"type"`
	Code int    `json:"code"`
}

type callResult struct {
	output json.RawMessage
	err    error
}

// session is one app connection with its own terminal client. The shell itself outlives it, because the
// process is a tmux client that the next session re-attaches.
//
// Everything stops through end: it closes ended, which releases every goroutine and pending call.
type session struct {
	cfg        Config
	conn       *websocket.Conn
	ended      chan struct{}
	endOnce    sync.Once
	connClosed chan struct{}

	input    chan []byte
	resizes  chan Size    // holds only the newest size
	received atomic.Int64 // grows with every byte, ping and pong from the app, which proves that it is alive
	sent     atomic.Int64 // bytes written, with those of the write in progress
	arrived  atomic.Int64 // how many of the sent bytes the app has confirmed, by answering a ping sent after them

	writeTurn chan struct{}     // held during a write, so a write's timeout covers only that write
	control   chan controlFrame // pings and pongs that wait for their turn

	mu           sync.Mutex
	capabilities []string
	pending      map[string]chan callResult
}

const (
	maxMissedPings = 5
	// slowestLink is the rate, in bytes a second, at which output still counts as on its way to the app.
	slowestLink = 16 << 10
	// maxQueued bounds the time that a dead app keeps its place, however much a tunnel buffers. 4 MB take 256 s.
	maxQueued = 5 * time.Minute
)

// The library's own Ping and pong give up after 5 s, and that ends the connection. A slow network with a full buffer
// holds up a write for longer, so these frames go through write instead. The library passes the opcode on as it is.
const (
	pingFrame websocket.MessageType = 9
	pongFrame websocket.MessageType = 10
)

type controlFrame struct {
	kind    websocket.MessageType
	payload []byte
}

func newSession(cfg Config, conn *websocket.Conn) *session {
	return &session{
		cfg:          cfg,
		conn:         conn,
		ended:        make(chan struct{}),
		connClosed:   make(chan struct{}),
		input:        make(chan []byte, 64),
		resizes:      make(chan Size, 1),
		capabilities: []string{},
		pending:      map[string]chan callResult{},
		writeTurn:    make(chan struct{}, 1),
		control:      make(chan controlFrame, 64),
	}
}

func (s *session) run() {
	var tasks sync.WaitGroup
	tasks.Go(s.runTerminal)
	tasks.Go(s.keepAlive)
	tasks.Go(s.sendControl)
	s.readFrames()
	s.end(websocket.StatusNormalClosure, "")
	tasks.Wait()
	<-s.connClosed
}

// end stops the session once. The close handshake runs in the background, because the peer may be gone.
func (s *session) end(code websocket.StatusCode, reason string) {
	s.endWith(func() { _ = s.conn.Close(code, reason) })
}

func (s *session) endWith(closeConn func()) {
	s.endOnce.Do(func() {
		close(s.ended)
		go func() {
			defer close(s.connClosed)
			closeConn()
		}()
	})
}

func (s *session) hasEnded() bool {
	select {
	case <-s.ended:
		return true
	default:
		return false
	}
}

// readFrames handles the app's frames until the connection is over.
func (s *session) readFrames() {
	for !s.hasEnded() {
		kind, reader, err := s.conn.Reader(context.Background())
		if err != nil {
			return
		}
		reader = &countingReader{reader: reader, count: &s.received}
		if kind == websocket.MessageBinary {
			// One byte more than allowed is enough to tell that a frame is too big.
			data, err := io.ReadAll(io.LimitReader(reader, maxBinaryFrame+1))
			if err != nil {
				return
			}
			if len(data) > maxBinaryFrame {
				s.end(websocket.StatusMessageTooBig, "binary frame too big")
				return
			}
			select {
			case s.input <- data:
			case <-s.ended:
			}
			continue
		}
		data, err := io.ReadAll(reader)
		if err != nil {
			return
		}
		s.handleText(data)
	}
}

func (s *session) handleText(data []byte) {
	var message clientMessage
	if err := json.Unmarshal(data, &message); err != nil {
		s.cfg.Logger.Warn("ignored a text frame that does not decode", "bytes", len(data))
		return
	}
	switch message.Type {
	case "hello":
		s.mu.Lock()
		s.capabilities = append([]string{}, message.Capabilities...)
		s.mu.Unlock()
		s.cfg.Logger.Info("app said hello", "capabilities", len(message.Capabilities))
	case "resize":
		const limit = 1<<16 - 1
		if message.Cols < 1 || message.Rows < 1 || message.Cols > limit || message.Rows > limit {
			s.cfg.Logger.Warn("ignored a resize out of range")
			return
		}
		// Only this goroutine sends, so after dropping an unread size there is always room.
		select {
		case <-s.resizes:
		default:
		}
		s.resizes <- Size{Cols: uint16(message.Cols), Rows: uint16(message.Rows)}
	case "result":
		s.finishCall(message)
	}
}

func (s *session) helloCapabilities() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.capabilities
}

// runTerminal starts the process at the app's size and pumps bytes until the process or the session ends.
func (s *session) runTerminal() {
	size := defaultSize
	wait := time.NewTimer(s.cfg.FirstResizeWait)
	defer wait.Stop()
	select {
	case size = <-s.resizes:
	case <-wait.C:
	case <-s.ended:
		return
	}
	process, err := s.cfg.Start(size)
	if err != nil {
		s.cfg.Logger.Error("the terminal process did not start", "error", err)
		s.end(websocket.StatusInternalError, "the terminal could not start")
		return
	}

	var tasks sync.WaitGroup
	defer tasks.Wait()
	tasks.Go(func() {
		<-s.ended
		_ = process.Close()
	})
	tasks.Go(func() { s.pumpInput(process) })
	tasks.Go(func() { s.pumpResizes(process) })

	buffer := make([]byte, 32<<10)
	for {
		n, err := process.Read(buffer)
		if n > 0 && s.write(context.Background(), websocket.MessageBinary, buffer[:n]) != nil {
			return
		}
		if err != nil {
			break
		}
	}
	code := process.Wait()
	if !s.hasEnded() {
		s.cfg.Logger.Info("terminal process exited", "code", code)
		_ = s.writeJSON(context.Background(), exitMessage{Type: "exit", Code: code})
		s.end(websocket.StatusNormalClosure, "")
	}
}

func (s *session) pumpInput(process Process) {
	for {
		select {
		case data := <-s.input:
			if _, err := process.Write(data); err != nil {
				return
			}
		case <-s.ended:
			return
		}
	}
}

func (s *session) pumpResizes(process Process) {
	for {
		select {
		case size := <-s.resizes:
			if err := process.Resize(size); err != nil {
				s.cfg.Logger.Warn("resize failed", "error", err)
			}
		case <-s.ended:
			return
		}
	}
}

// keepAlive pings the app and drops it after maxMissedPings without a sign of life. A pong cannot overtake a big
// frame that the app is still sending, such as a screenshot on a slow network, so received bytes count as an
// answer too. Sent bytes do not: a write succeeds as soon as the system buffers it, even when the app is gone.
// Output still on its way holds up the ping behind it, so the app gets the time that output takes on a slow link.
func (s *session) keepAlive() {
	ticker := time.NewTicker(s.cfg.PingInterval)
	defer ticker.Stop()
	missed, seen := 0, int64(0)
	for {
		select {
		case <-ticker.C:
		case <-s.ended:
			return
		}
		if received := s.received.Load(); received != seen {
			missed, seen = 0, received
		} else {
			missed++
		}
		queued := min(time.Duration(s.sent.Load()-s.arrived.Load())*time.Second/slowestLink, maxQueued)
		if missed >= maxMissedPings+int(queued/s.cfg.PingInterval) {
			if !s.hasEnded() {
				s.cfg.Logger.Warn("the app stopped answering pings")
			}
			s.endWith(func() { _ = s.conn.CloseNow() })
			return
		}
		s.queueControl(pingFrame, strconv.AppendInt(nil, s.sent.Load(), 10))
	}
}

// pinged answers the app's ping later, because the library would answer it while nothing else can be read.
func (s *session) pinged(_ context.Context, payload []byte) bool {
	s.received.Add(1)
	s.queueControl(pongFrame, bytes.Clone(payload)) // the library reuses payload
	return false
}

func (s *session) ponged(_ context.Context, payload []byte) {
	s.received.Add(1)
	if sent, err := strconv.ParseInt(string(payload), 10, 64); err == nil && sent > s.arrived.Load() && sent <= s.sent.Load() {
		s.arrived.Store(sent)
	}
}

// queueControl drops the frame when many wait already: the app then floods us with pings or takes nothing.
func (s *session) queueControl(kind websocket.MessageType, payload []byte) {
	select {
	case s.control <- controlFrame{kind, payload}:
	default:
	}
}

func (s *session) sendControl() {
	for {
		select {
		case frame := <-s.control:
			_ = s.write(context.Background(), frame.kind, frame.payload)
		case <-s.ended:
			return
		}
	}
}

// call sends one capability call and waits for its result, the end of the session, or ctx.
func (s *session) call(ctx context.Context, capability string, input json.RawMessage) (json.RawMessage, error) {
	id, err := s.cfg.NewID()
	if err != nil {
		return nil, err
	}
	answer := make(chan callResult, 1)
	s.mu.Lock()
	s.pending[id] = answer
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.pending, id)
		s.mu.Unlock()
	}()

	// In its own goroutine, so a slow connection cannot hold the caller past ctx. A call still waiting for its turn
	// then is not sent, because nobody waits for its answer.
	go func() {
		_ = s.writeJSON(ctx, callMessage{Type: "call", ID: id, Capability: capability, Input: input})
	}()
	select {
	case result := <-answer:
		return result.output, result.err
	case <-s.ended:
		return nil, terminal.ErrNotConnected
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// finishCall hands a result to the call that waits for it. One that came too late has no waiter and is dropped.
func (s *session) finishCall(message clientMessage) {
	result := callResult{output: message.Output}
	if message.Error != nil {
		result = callResult{err: message.Error}
	} else if message.Output == nil {
		result.output = json.RawMessage("null")
	}
	s.mu.Lock()
	answer := s.pending[message.ID]
	delete(s.pending, message.ID)
	s.mu.Unlock()
	if answer != nil {
		answer <- result
	}
}

func (s *session) writeJSON(turn context.Context, message any) error {
	data, err := terminal.EncodeJSON(message)
	if err != nil {
		return err
	}
	return s.write(turn, websocket.MessageText, data)
}

// write sends one frame. It waits for its turn until turn is done, and then sends nothing. A failed write can leave
// half a frame on the wire, so it ends the session.
func (s *session) write(turn context.Context, kind websocket.MessageType, data []byte) error {
	select {
	case s.writeTurn <- struct{}{}:
		defer func() { <-s.writeTurn }()
	case <-turn.Done():
	case <-s.ended:
	}
	if err := turn.Err(); err != nil {
		return err
	}
	if s.hasEnded() {
		return errors.New("the session has ended")
	}
	ctx, cancel := context.WithTimeout(context.Background(), s.cfg.WriteTimeout)
	defer cancel()
	s.sent.Add(int64(len(data)))
	err := s.conn.Write(ctx, kind, data)
	if err != nil {
		s.endWith(func() { _ = s.conn.CloseNow() })
	}
	return err
}

type countingReader struct {
	reader io.Reader
	count  *atomic.Int64
}

func (r *countingReader) Read(p []byte) (int, error) {
	n, err := r.reader.Read(p[:min(len(p), 32<<10)]) // the library fills p before it returns
	r.count.Add(int64(n))
	return n, err
}
