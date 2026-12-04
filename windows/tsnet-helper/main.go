package main

import (
	"bufio"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"tailscale.com/ipn"
	"tailscale.com/tsnet"
)

type eventMsg struct {
	Type      string `json:"type"`
	State     string `json:"state,omitempty"`
	IP        string `json:"ip,omitempty"`
	ProxyPort int    `json:"proxyPort,omitempty"`
	URL       string `json:"url,omitempty"`
	Message   string `json:"message,omitempty"`
}

var outMu sync.Mutex

func emit(msg eventMsg) {
	outMu.Lock()
	defer outMu.Unlock()
	b, _ := json.Marshal(msg)
	fmt.Println(string(b))
}

func main() {
	stateDir := flag.String("state-dir", "", "tsnet state directory")
	hostname := flag.String("hostname", "censhare-windows", "Tailscale hostname")
	authKey := flag.String("auth-key", "", "optional Tailscale auth key")
	controlURL := flag.String("control-url", "", "optional Headscale control server URL (empty = official)")
	forwardPort := flag.Int("forward-port", 53317, "local CenShare port to forward incoming Tailscale traffic to")
	flag.Parse()

	if *stateDir == "" {
		home, _ := os.UserConfigDir()
		*stateDir = filepath.Join(home, "CenShare", "tsnet")
	}
	if err := os.MkdirAll(*stateDir, 0o700); err != nil {
		emit(eventMsg{Type: "error", Message: err.Error()})
		os.Exit(1)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Exit automatically if parent process closes stdin.
	go func() {
		_, _ = io.Copy(io.Discard, os.Stdin)
		cancel()
	}()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		cancel()
	}()

	srv := &tsnet.Server{
		Hostname:   sanitizeHostname(*hostname),
		Dir:        *stateDir,
		AuthKey:    strings.TrimSpace(*authKey),
		ControlURL: strings.TrimSpace(*controlURL),
		Logf:       func(string, ...any) {},
	}
	defer srv.Close()

	emit(eventMsg{Type: "status", State: "starting"})

	// Watch local client bus for AuthURL and Running state.
	lc, err := srv.LocalClient()
	if err != nil {
		emit(eventMsg{Type: "error", Message: err.Error()})
		os.Exit(1)
	}

	proxyAddr, err := startHTTPProxy(ctx, srv)
	if err != nil {
		emit(eventMsg{Type: "error", Message: "proxy listen failed: " + err.Error()})
		os.Exit(1)
	}

	// Poll status until Running or context cancelled, and watch IPN bus for auth URLs.
	go func() {
		watcher, err := lc.WatchIPNBus(ctx, ipn.NotifyInitialState)
		if err != nil {
			return
		}
		defer watcher.Close()
		var lastAuthURL string
		var lastIP string
		for {
			n, err := watcher.Next()
			if err != nil {
				return
			}
			if n.BrowseToURL != nil && *n.BrowseToURL != "" && *n.BrowseToURL != lastAuthURL {
				lastAuthURL = *n.BrowseToURL
				emit(eventMsg{Type: "auth_url", URL: lastAuthURL})
			}
			if n.State != nil && *n.State == ipn.Running {
				st, err := lc.Status(ctx)
				if err == nil && len(st.TailscaleIPs) > 0 {
					ip := ""
					for _, addr := range st.TailscaleIPs {
						if addr.Is4() {
							ip = addr.String()
							break
						}
					}
					if ip == "" {
						ip = st.TailscaleIPs[0].String()
					}
					if ip != lastIP {
						lastIP = ip
						emit(eventMsg{
							Type:      "ready",
							IP:        ip,
							ProxyPort: proxyAddr.Port,
						})
					}
				}
			}
		}
	}()

	if _, err := srv.Up(ctx); err != nil && ctx.Err() == nil {
		emit(eventMsg{Type: "error", Message: err.Error()})
		os.Exit(1)
	}
	if *forwardPort > 0 {
		go startInboundForwarder(ctx, srv, *forwardPort)
	}

	<-ctx.Done()
}

func startHTTPProxy(ctx context.Context, srv *tsnet.Server) (*net.TCPAddr, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	go func() {
		<-ctx.Done()
		_ = ln.Close()
	}()

	transport := &http.Transport{
		DialContext: func(dialCtx context.Context, network, addr string) (net.Conn, error) {
			return srv.Dial(dialCtx, network, addr)
		},
		MaxIdleConns:        16,
		IdleConnTimeout:     30 * time.Second,
		TLSHandshakeTimeout: 5 * time.Second,
	}

	httpSrv := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method == http.MethodConnect {
				handleConnect(w, r, srv)
				return
			}
			if r.URL.Host == "" && r.URL.Path == "/peers" {
				handlePeers(w, r, srv)
				return
			}
			handleHTTPForward(w, r, transport)
		}),
	}

	go func() {
		_ = httpSrv.Serve(ln)
	}()

	return ln.Addr().(*net.TCPAddr), nil
}

func handlePeers(w http.ResponseWriter, r *http.Request, srv *tsnet.Server) {
	type peerInfo struct {
		IP       string `json:"ip"`
		Hostname string `json:"hostname"`
		Online   bool   `json:"online"`
	}
	lc, err := srv.LocalClient()
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	st, err := lc.Status(r.Context())
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	peers := make([]peerInfo, 0, len(st.Peer))
	for _, p := range st.Peer {
		if !p.Online {
			continue
		}
		ip := ""
		for _, addr := range p.TailscaleIPs {
			if addr.Is4() {
				ip = addr.String()
				break
			}
		}
		if ip == "" && len(p.TailscaleIPs) > 0 {
			ip = p.TailscaleIPs[0].String()
		}
		if ip != "" {
			peers = append(peers, peerInfo{
				IP:       ip,
				Hostname: p.HostName,
				Online:   p.Online,
			})
		}
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"peers": peers})
}

func handleConnect(w http.ResponseWriter, r *http.Request, srv *tsnet.Server) {
	dialCtx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	targetConn, err := srv.Dial(dialCtx, "tcp", r.Host)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	hj, ok := w.(http.Hijacker)
	if !ok {
		_ = targetConn.Close()
		http.Error(w, "hijack unsupported", http.StatusInternalServerError)
		return
	}
	clientConn, buf, err := hj.Hijack()
	if err != nil {
		_ = targetConn.Close()
		return
	}
	_, _ = clientConn.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n"))
	if buf.Reader.Buffered() > 0 {
		if b, err := buf.Peek(buf.Reader.Buffered()); err == nil {
			_, _ = targetConn.Write(b)
		}
	}
	go func() {
		_, _ = io.Copy(targetConn, clientConn)
		_ = targetConn.Close()
	}()
	go func() {
		_, _ = io.Copy(clientConn, targetConn)
		_ = clientConn.Close()
	}()
}

func handleHTTPForward(w http.ResponseWriter, r *http.Request, transport *http.Transport) {
	outReq := r.Clone(r.Context())
	outReq.RequestURI = ""
	if outReq.URL.Scheme == "" {
		outReq.URL.Scheme = "http"
	}
	if outReq.URL.Host == "" {
		outReq.URL.Host = r.Host
	}
	resp, err := transport.RoundTrip(outReq)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()
	for k, vals := range resp.Header {
		for _, v := range vals {
			w.Header().Add(k, v)
		}
	}
	w.WriteHeader(resp.StatusCode)
	_, _ = io.Copy(w, resp.Body)
}

func startInboundForwarder(ctx context.Context, srv *tsnet.Server, port int) {
	ln, err := srv.Listen("tcp", fmt.Sprintf(":%d", port))
	if err != nil {
		return
	}
	go func() {
		<-ctx.Done()
		_ = ln.Close()
	}()
	localTarget := fmt.Sprintf("127.0.0.1:%d", port)
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go func(src net.Conn) {
			defer src.Close()
			dst, err := net.DialTimeout("tcp", localTarget, 3*time.Second)
			if err != nil {
				return
			}
			defer dst.Close()
			done := make(chan struct{}, 2)
			go func() {
				_, _ = io.Copy(dst, src)
				if cw, ok := dst.(interface{ CloseWrite() error }); ok {
					_ = cw.CloseWrite()
				}
				done <- struct{}{}
			}()
			go func() {
				_, _ = io.Copy(src, dst)
				if cw, ok := src.(interface{ CloseWrite() error }); ok {
					_ = cw.CloseWrite()
				}
				done <- struct{}{}
			}()
			<-done
			<-done
		}(c)
	}
}

func sanitizeHostname(raw string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(raw)) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' {
			b.WriteRune(r)
		} else if r == ' ' || r == '_' {
			b.WriteRune('-')
		}
	}
	s := strings.Trim(b.String(), "-")
	if s == "" {
		return "censhare-windows"
	}
	if len(s) > 63 {
		s = s[:63]
	}
	return s
}

// Keep bufio referenced if needed for future line protocols.
var _ = bufio.NewReader
