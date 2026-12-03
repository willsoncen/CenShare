package main

/*
#include <jni.h>
#include <stdlib.h>

static jstring makeJString(JNIEnv* env, const char* s) {
    return (*env)->NewStringUTF(env, s ? s : "");
}

static const char* getJString(JNIEnv* env, jstring s) {
    if (!s) return NULL;
    return (*env)->GetStringUTFChars(env, s, NULL);
}

static void relJString(JNIEnv* env, jstring s, const char* c) {
    if (s && c) (*env)->ReleaseStringUTFChars(env, s, c);
}
*/
import "C"

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
	"unsafe"

	"tailscale.com/ipn"
	"tailscale.com/tsnet"
)

type statusSnapshot struct {
	State     string `json:"state"`
	IP        string `json:"ip,omitempty"`
	ProxyPort int    `json:"proxyPort,omitempty"`
	AuthURL   string `json:"authUrl,omitempty"`
	Error     string `json:"error,omitempty"`
}

var (
	mu     sync.Mutex
	cancel context.CancelFunc
	snap   = statusSnapshot{State: "stopped"}
)

func setSnap(next statusSnapshot) {
	mu.Lock()
	snap = next
	mu.Unlock()
}

//export Java_cn_cen_censhare_net_TsnetBridge_nativeStart
func Java_cn_cen_censhare_net_TsnetBridge_nativeStart(
	env *C.JNIEnv,
	obj C.jobject,
	jStateDir C.jstring,
	jHostname C.jstring,
	jAuthKey C.jstring,
	jForwardPort C.jint,
) {
	_ = obj
	cStateDir := C.getJString(env, jStateDir)
	stateDir := ""
	if cStateDir != nil {
		stateDir = C.GoString(cStateDir)
		C.relJString(env, jStateDir, cStateDir)
	}

	cHostname := C.getJString(env, jHostname)
	hostname := "censhare-android"
	if cHostname != nil {
		hostname = C.GoString(cHostname)
		C.relJString(env, jHostname, cHostname)
	}

	cAuthKey := C.getJString(env, jAuthKey)
	authKey := ""
	if cAuthKey != nil {
		authKey = C.GoString(cAuthKey)
		C.relJString(env, jAuthKey, cAuthKey)
	}

	forwardPort := int(jForwardPort)

	stopInternal()

	ctx, cfn := context.WithCancel(context.Background())
	mu.Lock()
	cancel = cfn
	snap = statusSnapshot{State: "starting"}
	mu.Unlock()

	go runNode(ctx, stateDir, hostname, authKey, forwardPort)
}

//export Java_cn_cen_censhare_net_TsnetBridge_nativeStop
func Java_cn_cen_censhare_net_TsnetBridge_nativeStop(env *C.JNIEnv, obj C.jobject) {
	_ = env
	_ = obj
	stopInternal()
}

//export Java_cn_cen_censhare_net_TsnetBridge_nativeStatusJson
func Java_cn_cen_censhare_net_TsnetBridge_nativeStatusJson(env *C.JNIEnv, obj C.jobject) C.jstring {
	_ = obj
	mu.Lock()
	s := snap
	mu.Unlock()
	b, _ := json.Marshal(s)
	cs := C.CString(string(b))
	defer C.free(unsafe.Pointer(cs))
	return C.makeJString(env, cs)
}

func stopInternal() {
	mu.Lock()
	if cancel != nil {
		cancel()
		cancel = nil
	}
	snap = statusSnapshot{State: "stopped"}
	mu.Unlock()
}

func runNode(ctx context.Context, stateDir, hostname, authKey string, forwardPort int) {
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		setSnap(statusSnapshot{State: "error", Error: err.Error()})
		return
	}

	srv := &tsnet.Server{
		Hostname: sanitizeHostname(hostname),
		Dir:      stateDir,
		AuthKey:  strings.TrimSpace(authKey),
		Logf:     func(string, ...any) {},
	}
	defer srv.Close()

	lc, err := srv.LocalClient()
	if err != nil {
		setSnap(statusSnapshot{State: "error", Error: err.Error()})
		return
	}

	proxyAddr, err := startHTTPProxy(ctx, srv)
	if err != nil {
		setSnap(statusSnapshot{State: "error", Error: "proxy listen failed: " + err.Error()})
		return
	}

	if forwardPort > 0 {
		go startInboundForwarder(ctx, srv, forwardPort)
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
				setSnap(statusSnapshot{
					State:   "needs_auth",
					AuthURL: *n.BrowseToURL,
				})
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
					setSnap(statusSnapshot{
						State:     "connected",
						IP:        ip,
						ProxyPort: proxyAddr.Port,
					})
				}
			}
		}
	}()

	if _, err := srv.Up(ctx); err != nil && ctx.Err() == nil {
		setSnap(statusSnapshot{State: "error", Error: err.Error()})
		return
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
			handleHTTPForward(w, r, transport)
		}),
	}
	go func() {
		_ = httpSrv.Serve(ln)
	}()
	return ln.Addr().(*net.TCPAddr), nil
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
				done <- struct{}{}
			}()
			go func() {
				_, _ = io.Copy(src, dst)
				done <- struct{}{}
			}()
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
		return "censhare-android"
	}
	if len(s) > 63 {
		s = s[:63]
	}
	return s
}

func main() {}
