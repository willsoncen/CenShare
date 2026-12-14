package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unsafe"

	"tailscale.com/ipn"
	"tailscale.com/net/netmon"
	"tailscale.com/tsnet"
)

type statusSnapshot struct {
	State     string `json:"state"`
	IP        string `json:"ip,omitempty"`
	ProxyPort int    `json:"proxyPort,omitempty"`
	AuthURL   string `json:"authUrl,omitempty"`
	Error     string `json:"error,omitempty"`
}

type ohosIfaceDTO struct {
	Name      string   `json:"name"`
	Index     int      `json:"index"`
	MTU       int      `json:"mtu"`
	Up        bool     `json:"up"`
	Loopback  bool     `json:"loopback"`
	Multicast bool     `json:"multicast"`
	Addrs     []string `json:"addrs"`
}

var (
	mu           sync.Mutex
	cancel       context.CancelFunc
	nodeDone     chan struct{}
	nodeGen      uint64
	snap         = statusSnapshot{State: "stopped"}
	cachedIfaces []netmon.Interface
)

func init() {
	netmon.RegisterInterfaceGetter(getOhosInterfaces)
}

func getOhosInterfaces() ([]netmon.Interface, error) {
	mu.Lock()
	list := make([]netmon.Interface, len(cachedIfaces))
	copy(list, cachedIfaces)
	mu.Unlock()
	if len(list) > 0 {
		return list, nil
	}
	return []netmon.Interface{
		{
			Interface: &net.Interface{
				Index: 1,
				MTU:   65536,
				Name:  "lo",
				Flags: net.FlagUp | net.FlagLoopback | net.FlagRunning,
			},
			AltAddrs: []net.Addr{
				&net.IPNet{IP: net.IPv4(127, 0, 0, 1), Mask: net.CIDRMask(8, 32)},
			},
		},
	}, nil
}

func setSnap(next statusSnapshot) {
	mu.Lock()
	snap = next
	mu.Unlock()
}

func setSnapForGen(gen uint64, next statusSnapshot) {
	mu.Lock()
	if gen == nodeGen {
		snap = next
	}
	mu.Unlock()
}

//export TsnetSetInterfaces
func TsnetSetInterfaces(cJson *C.char) {
	defer func() {
		if r := recover(); r != nil {
			setSnap(statusSnapshot{State: "error", Error: fmt.Sprintf("iface panic: %v", r)})
		}
	}()
	if cJson == nil {
		return
	}
	raw := C.GoString(cJson)
	var dtos []ohosIfaceDTO
	if err := json.Unmarshal([]byte(raw), &dtos); err != nil {
		return
	}
	out := make([]netmon.Interface, 0, len(dtos))
	for _, d := range dtos {
		var flags net.Flags
		if d.Up {
			flags |= net.FlagUp | net.FlagRunning
		}
		if d.Loopback {
			flags |= net.FlagLoopback
		}
		if d.Multicast {
			flags |= net.FlagMulticast
		}
		altAddrs := make([]net.Addr, 0, len(d.Addrs))
		for _, a := range d.Addrs {
			if p, err := netip.ParsePrefix(a); err == nil {
				ip := net.IP(p.Addr().AsSlice())
				bits := 32
				if p.Addr().Is6() {
					bits = 128
				}
				altAddrs = append(altAddrs, &net.IPNet{
					IP:   ip,
					Mask: net.CIDRMask(p.Bits(), bits),
				})
			}
		}
		mtu := d.MTU
		if mtu <= 0 {
			mtu = 1500
		}
		out = append(out, netmon.Interface{
			Interface: &net.Interface{
				Index: d.Index,
				MTU:   mtu,
				Name:  d.Name,
				Flags: flags,
			},
			AltAddrs: altAddrs,
		})
	}
	mu.Lock()
	cachedIfaces = out
	mu.Unlock()
}

//export TsnetStart
func TsnetStart(cStateDir, cHostname, cAuthKey, cControlURL *C.char, forwardPort C.int) {
	stateDir := ""
	if cStateDir != nil {
		stateDir = C.GoString(cStateDir)
	}
	hostname := "censhare-harmonyos"
	if cHostname != nil && C.GoString(cHostname) != "" {
		hostname = C.GoString(cHostname)
	}
	authKey := ""
	if cAuthKey != nil {
		authKey = C.GoString(cAuthKey)
	}
	controlURL := ""
	if cControlURL != nil {
		controlURL = C.GoString(cControlURL)
	}

	prevDone := stopInternal()

	ctx, cfn := context.WithCancel(context.Background())
	done := make(chan struct{})
	mu.Lock()
	nodeGen++
	gen := nodeGen
	cancel = cfn
	nodeDone = done
	snap = statusSnapshot{State: "starting"}
	mu.Unlock()

	go runNode(ctx, gen, prevDone, done, stateDir, hostname, authKey, controlURL, int(forwardPort))
}

//export TsnetStop
func TsnetStop() {
	stopInternal()
}

//export TsnetStatusJson
func TsnetStatusJson() *C.char {
	mu.Lock()
	s := snap
	mu.Unlock()
	b, _ := json.Marshal(s)
	return C.CString(string(b))
}

//export TsnetFree
func TsnetFree(p *C.char) {
	if p != nil {
		C.free(unsafe.Pointer(p))
	}
}

func stopInternal() chan struct{} {
	mu.Lock()
	nodeGen++
	if cancel != nil {
		cancel()
		cancel = nil
	}
	prev := nodeDone
	nodeDone = nil
	snap = statusSnapshot{State: "stopped"}
	mu.Unlock()
	return prev
}

func pickIPv4(addrs []netip.Addr) string {
	for _, addr := range addrs {
		if addr.Is4() {
			return addr.String()
		}
	}
	if len(addrs) > 0 {
		return addrs[0].String()
	}
	return ""
}

func runNode(
	ctx context.Context,
	gen uint64,
	prevDone chan struct{},
	done chan struct{},
	stateDir, hostname, authKey, controlURL string,
	forwardPort int,
) {
	defer close(done)
	defer func() {
		if r := recover(); r != nil {
			setSnapForGen(gen, statusSnapshot{State: "error", Error: fmt.Sprintf("panic: %v", r)})
		}
	}()
	// Wait for previous tsnet.Server to close so stateDir lock files never collide.
	if prevDone != nil {
		select {
		case <-prevDone:
		case <-time.After(5 * time.Second):
		case <-ctx.Done():
			return
		}
	}
	if ctx.Err() != nil {
		return
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		setSnapForGen(gen, statusSnapshot{State: "error", Error: err.Error()})
		return
	}
	cacheDir := filepath.Join(stateDir, "cache")
	configDir := filepath.Join(stateDir, "config")
	tmpDir := filepath.Join(stateDir, "tmp")
	_ = os.MkdirAll(cacheDir, 0o700)
	_ = os.MkdirAll(configDir, 0o700)
	_ = os.MkdirAll(tmpDir, 0o700)
	_ = os.Setenv("HOME", stateDir)
	_ = os.Setenv("XDG_CACHE_HOME", cacheDir)
	_ = os.Setenv("XDG_CONFIG_HOME", configDir)
	_ = os.Setenv("TMPDIR", tmpDir)

	srv := &tsnet.Server{
		Hostname:   sanitizeHostname(hostname),
		Dir:        stateDir,
		AuthKey:    strings.TrimSpace(authKey),
		ControlURL: strings.TrimSpace(controlURL),
		Logf:       func(string, ...any) {},
	}
	defer srv.Close()

	lc, err := srv.LocalClient()
	if err != nil {
		setSnapForGen(gen, statusSnapshot{State: "error", Error: err.Error()})
		return
	}

	proxyAddr, err := startHTTPProxy(ctx, srv)
	if err != nil {
		setSnapForGen(gen, statusSnapshot{State: "error", Error: "proxy listen failed: " + err.Error()})
		return
	}

	go func() {
		watcher, err := lc.WatchIPNBus(ctx, ipn.NotifyInitialState)
		if err != nil {
			return
		}
		defer watcher.Close()
		for {
			n, err := watcher.Next()
			if err != nil {
				return
			}
			if n.BrowseToURL != nil && *n.BrowseToURL != "" {
				setSnapForGen(gen, statusSnapshot{
					State:   "needs_auth",
					AuthURL: *n.BrowseToURL,
				})
			}
			if n.State != nil && *n.State == ipn.Running {
				st, err := lc.Status(ctx)
				if err == nil && len(st.TailscaleIPs) > 0 {
					if ip := pickIPv4(st.TailscaleIPs); ip != "" {
						setSnapForGen(gen, statusSnapshot{
							State:     "connected",
							IP:        ip,
							ProxyPort: proxyAddr.Port,
						})
					}
				}
			}
		}
	}()

	st, err := srv.Up(ctx)
	if err != nil {
		if ctx.Err() == nil {
			setSnapForGen(gen, statusSnapshot{State: "error", Error: err.Error()})
		}
		return
	}
	if st != nil && len(st.TailscaleIPs) > 0 {
		if ip := pickIPv4(st.TailscaleIPs); ip != "" {
			setSnapForGen(gen, statusSnapshot{
				State:     "connected",
				IP:        ip,
				ProxyPort: proxyAddr.Port,
			})
		}
	}
	if forwardPort > 0 {
		go startInboundForwarder(ctx, srv, forwardPort)
	}
	<-ctx.Done()
}

func startHTTPProxy(ctx context.Context, srv *tsnet.Server) (*net.TCPAddr, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}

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
			if target := r.Header.Get("X-Tsnet-Target"); target != "" {
				r.Header.Del("X-Tsnet-Target")
				r.URL.Scheme = "http"
				r.URL.Host = target
				r.Host = target
			}
			handleHTTPForward(w, r, transport)
		}),
	}
	go func() {
		<-ctx.Done()
		_ = httpSrv.Close()
		_ = ln.Close()
		transport.CloseIdleConnections()
	}()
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
		if ip := pickIPv4(p.TailscaleIPs); ip != "" {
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

var hopHeaders = []string{
	"Connection",
	"Keep-Alive",
	"Proxy-Authenticate",
	"Proxy-Authorization",
	"Proxy-Connection",
	"Te",
	"Trailer",
	"Transfer-Encoding",
	"Upgrade",
}

func handleHTTPForward(w http.ResponseWriter, r *http.Request, transport *http.Transport) {
	outReq := r.Clone(r.Context())
	outReq.RequestURI = ""
	for _, h := range hopHeaders {
		outReq.Header.Del(h)
	}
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
	for _, h := range hopHeaders {
		w.Header().Del(h)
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
		return "censhare-harmonyos"
	}
	if len(s) > 63 {
		s = s[:63]
	}
	return s
}

func main() {}
