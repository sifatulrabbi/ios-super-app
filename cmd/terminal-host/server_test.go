package main

import (
	"io"
	"net"
	"net/http"
	"syscall"
	"testing"
	"time"
)

// Takes as long as the server's read timeout.
func TestAClientThatNeverSendsItsBodyIsCutOff(t *testing.T) {
	t.Parallel()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := appServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
	}))
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { _ = server.Close() })

	client, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if _, err := io.WriteString(client, "GET /v1/terminal HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	_ = client.SetReadDeadline(time.Now().Add(15 * time.Second))
	if _, err := io.ReadAll(client); err != nil {
		t.Fatalf("the connection is still open: %v", err)
	}
}

func TestAConnectionKeepsLittleOutputWaitingInTheKernel(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	// An accepted connection starts with the listener's buffer. A big one stands in for the megabytes Linux grows to.
	control(t, listener.(*net.TCPListener), func(fd int) error {
		return syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_SNDBUF, 4<<20)
	})
	buffered := make(chan int, 1)
	server := appServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		// Taken over, as a WebSocket takes it over.
		conn, _, err := http.NewResponseController(w).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.Close()
		control(t, conn.(*net.TCPConn), func(fd int) error {
			size, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_SNDBUF)
			buffered <- size
			return err
		})
	}))
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { _ = server.Close() })

	client, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if _, err := io.WriteString(client, "GET / HTTP/1.1\r\nHost: x\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	const most = 256 << 10 // 128 KiB, which Linux reports doubled
	select {
	case size := <-buffered:
		if size > most {
			t.Fatalf("the send buffer is %d bytes, want at most %d", size, most)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the request never reached the handler")
	}
}

// control runs f on the socket under c.
func control(t *testing.T, c syscall.Conn, f func(fd int) error) {
	t.Helper()
	raw, err := c.SyscallConn()
	if err != nil {
		t.Error(err)
		return
	}
	var failed error
	if err := raw.Control(func(fd uintptr) { failed = f(int(fd)) }); err != nil || failed != nil {
		t.Error(err, failed)
	}
}
