package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/tsnet"
)

type statusResponse struct {
	State        string     `json:"state"`
	AuthURL      string     `json:"authURL,omitempty"`
	SelfIP       string     `json:"selfIP,omitempty"`
	Hostname     string     `json:"hostname,omitempty"`
	TailnetName  string     `json:"tailnetName,omitempty"`
	LoginName    string     `json:"loginName,omitempty"`
	Error        string     `json:"error,omitempty"`
	Peers        []peerInfo `json:"peers,omitempty"`
}

type peerInfo struct {
	HostName string `json:"hostName"`
	DNSName  string `json:"dnsName"`
	IP       string `json:"ip"`
	OS       string `json:"os"`
	Online   bool   `json:"online"`
}

type forwardResponse struct {
	ID    int64  `json:"id,omitempty"`
	Port  int    `json:"port,omitempty"`
	Error string `json:"error,omitempty"`
}

type activeForward struct {
	listener net.Listener
	cancel   context.CancelFunc
}

var (
	mu            sync.Mutex
	server        *tsnet.Server
	localClient   *local.Client
	runCtx        context.Context
	runCancel     context.CancelFunc
	lastAuthURL   string
	lastError     string
	loginStarted  bool
	forwards      = map[int64]*activeForward{}
	nextForwardID atomic.Int64

	logMu   sync.Mutex
	logRing []string
)

func appendLog(format string, args ...any) {
	msg := fmt.Sprintf("[%s] %s", time.Now().Format("15:04:05"), fmt.Sprintf(format, args...))
	logMu.Lock()
	logRing = append(logRing, msg)
	if len(logRing) > 60 {
		logRing = logRing[len(logRing)-60:]
	}
	logMu.Unlock()
}

func jsonCString(v any) *C.char {
	b, err := json.Marshal(v)
	if err != nil {
		return C.CString(`{"error":"json marshal failed"}`)
	}
	return C.CString(string(b))
}

//export tsnet_free_string
func tsnet_free_string(s *C.char) {
	if s != nil {
		C.free(unsafe.Pointer(s))
	}
}

//export tsnet_start
func tsnet_start(stateDirC *C.char, hostnameC *C.char, authKeyC *C.char) *C.char {
	stateDir := strings.TrimSpace(C.GoString(stateDirC))
	hostname := strings.TrimSpace(C.GoString(hostnameC))
	authKey := strings.TrimSpace(C.GoString(authKeyC))

	if hostname == "" {
		hostname = "iconnector-iphone"
	}
	if stateDir == "" {
		return jsonCString(statusResponse{State: "Error", Error: "stateDir is empty"})
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return jsonCString(statusResponse{State: "Error", Error: fmt.Sprintf("mkdir failed: %v", err)})
	}

	mu.Lock()
	if server != nil {
		// Already started; if a new authKey is supplied, restart cleanly.
		if authKey == "" {
			mu.Unlock()
			return tsnet_get_status_json()
		}
		stopLocked()
	}

	ctx, cancel := context.WithCancel(context.Background())
	runCtx = ctx
	runCancel = cancel
	lastAuthURL = ""
	lastError = ""
	loginStarted = false

	srv := &tsnet.Server{
		Dir:      stateDir,
		Hostname: hostname,
		AuthKey:  authKey,
		Logf: func(format string, args ...any) {
			appendLog(format, args...)
		},
		UserLogf: func(format string, args ...any) {
			appendLog(format, args...)
		},
	}

	if err := srv.Start(); err != nil {
		cancel()
		lastError = err.Error()
		mu.Unlock()
		return jsonCString(statusResponse{State: "Error", Error: err.Error()})
	}

	lc, err := srv.LocalClient()
	if err != nil {
		_ = srv.Close()
		cancel()
		lastError = err.Error()
		mu.Unlock()
		return jsonCString(statusResponse{State: "Error", Error: err.Error()})
	}

	server = srv
	localClient = lc
	mu.Unlock()

	appendLog("tsnet server started (hostname=%s)", hostname)

	// Watch IPN bus in background to capture AuthURL promptly and auto-trigger interactive login when needed.
	go watchBus(ctx, lc, authKey != "")

	return tsnet_get_status_json()
}

func watchBus(ctx context.Context, lc *local.Client, hasAuthKey bool) {
	for {
		if ctx.Err() != nil {
			return
		}
		watcher, err := lc.WatchIPNBus(ctx, ipn.NotifyInitialState|ipn.NotifyNoPrivateKeys)
		if err != nil {
			appendLog("WatchIPNBus error: %v", err)
			select {
			case <-ctx.Done():
				return
			case <-time.After(1 * time.Second):
				continue
			}
		}

		for {
			n, err := watcher.Next()
			if err != nil {
				_ = watcher.Close()
				break
			}
			if n.BrowseToURL != nil && *n.BrowseToURL != "" {
				mu.Lock()
				lastAuthURL = *n.BrowseToURL
				mu.Unlock()
				appendLog("AuthURL received")
			}
			if n.State != nil {
				st := *n.State
				appendLog("Backend state -> %s", st.String())
				if st == ipn.Running {
					mu.Lock()
					lastAuthURL = ""
					lastError = ""
					mu.Unlock()
				} else if st == ipn.NeedsLogin && !hasAuthKey {
					mu.Lock()
					shouldTrigger := !loginStarted
					if shouldTrigger {
						loginStarted = true
					}
					mu.Unlock()
					if shouldTrigger {
						go func() {
							loginCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
							defer cancel()
							if err := lc.StartLoginInteractive(loginCtx); err != nil {
								appendLog("StartLoginInteractive error: %v", err)
								mu.Lock()
								loginStarted = false
								mu.Unlock()
							}
						}()
					}
				}
			}
		}

		select {
		case <-ctx.Done():
			return
		case <-time.After(500 * time.Millisecond):
		}
	}
}

//export tsnet_request_login_url
func tsnet_request_login_url() *C.char {
	mu.Lock()
	lc := localClient
	ctx := runCtx
	mu.Unlock()

	if lc == nil || ctx == nil {
		return jsonCString(statusResponse{State: "Stopped", Error: "tsnet not started"})
	}

	callCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if err := lc.StartLoginInteractive(callCtx); err != nil {
		appendLog("Manual StartLoginInteractive error: %v", err)
	}
	return tsnet_get_status_json()
}

//export tsnet_get_status_json
func tsnet_get_status_json() *C.char {
	mu.Lock()
	lc := localClient
	srv := server
	ctx := runCtx
	cachedURL := lastAuthURL
	cachedErr := lastError
	mu.Unlock()

	if srv == nil || lc == nil || ctx == nil {
		return jsonCString(statusResponse{
			State: "Stopped",
			Error: cachedErr,
		})
	}

	callCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	st, err := lc.Status(callCtx)
	if err != nil {
		return jsonCString(statusResponse{
			State:   "Starting",
			AuthURL: cachedURL,
			Error:   err.Error(),
		})
	}

	resp := statusResponse{
		State:    st.BackendState,
		AuthURL:  st.AuthURL,
		Hostname: srv.Hostname,
	}
	if resp.AuthURL == "" && st.BackendState == "NeedsLogin" {
		resp.AuthURL = cachedURL
	}
	if st.CurrentTailnet != nil {
		resp.TailnetName = st.CurrentTailnet.Name
	}
	if st.Self != nil {
		if len(st.Self.TailscaleIPs) > 0 {
			resp.SelfIP = st.Self.TailscaleIPs[0].String()
		}
		if user, ok := st.User[st.Self.UserID]; ok {
			resp.LoginName = user.LoginName
		}
	}

	if st.Peer != nil {
		for _, p := range st.Peer {
			if p == nil || len(p.TailscaleIPs) == 0 {
				continue
			}
			resp.Peers = append(resp.Peers, peerInfo{
				HostName: p.HostName,
				DNSName:  strings.TrimSuffix(p.DNSName, "."),
				IP:       p.TailscaleIPs[0].String(),
				OS:       p.OS,
				Online:   p.Online,
			})
		}
	}

	return jsonCString(resp)
}

//export tsnet_open_forward
func tsnet_open_forward(targetAddrC *C.char) *C.char {
	targetAddr := strings.TrimSpace(C.GoString(targetAddrC))
	if targetAddr == "" {
		return jsonCString(forwardResponse{Error: "target address is empty"})
	}

	mu.Lock()
	srv := server
	parentCtx := runCtx
	mu.Unlock()

	if srv == nil || parentCtx == nil {
		return jsonCString(forwardResponse{Error: "内置 Tailscale 未启动，请先在首页开启并登录"})
	}

	// 先在 Go 侧通过 tsnet 真正拨通远端 TCP（允许最多 25 秒用于 DERP/WireGuard 冷启动握手），
	// 避免占用 Citadel 10 秒的 SSH loginTimeout 导致 NIOCore.ChannelError error 0 超时。
	dialCtx, dialCancel := context.WithTimeout(parentCtx, 25*time.Second)
	appendLog("pre-dialing %s via tsnet...", targetAddr)
	remoteConn, err := srv.Dial(dialCtx, "tcp", targetAddr)
	dialCancel()
	if err != nil {
		appendLog("pre-dial %s failed: %v", targetAddr, err)
		return jsonCString(forwardResponse{Error: fmt.Sprintf("Tailscale 拨号 %s 失败: %v", targetAddr, err)})
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		_ = remoteConn.Close()
		return jsonCString(forwardResponse{Error: fmt.Sprintf("local listen failed: %v", err)})
	}

	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		_ = remoteConn.Close()
		return jsonCString(forwardResponse{Error: "failed to resolve local forward port"})
	}

	fwdCtx, fwdCancel := context.WithCancel(parentCtx)
	id := nextForwardID.Add(1)

	mu.Lock()
	forwards[id] = &activeForward{
		listener: ln,
		cancel:   fwdCancel,
	}
	mu.Unlock()

	appendLog("forward #%d pre-dialed %s -> local 127.0.0.1:%d", id, targetAddr, tcpAddr.Port)
	go servePreDialedForward(fwdCtx, ln, remoteConn, targetAddr, id)

	return jsonCString(forwardResponse{
		ID:   id,
		Port: tcpAddr.Port,
	})
}

func servePreDialedForward(ctx context.Context, ln net.Listener, remoteConn net.Conn, targetAddr string, id int64) {
	defer func() {
		_ = ln.Close()
		_ = remoteConn.Close()
		mu.Lock()
		delete(forwards, id)
		mu.Unlock()
	}()

	// 等待 Swift 侧本地连接接入（最多 15 秒）
	if tcpLn, ok := ln.(*net.TCPListener); ok {
		_ = tcpLn.SetDeadline(time.Now().Add(15 * time.Second))
	}

	localConn, err := ln.Accept()
	if err != nil {
		if !errors.Is(err, net.ErrClosed) {
			appendLog("forward #%d local accept error: %v", id, err)
		}
		return
	}
	defer localConn.Close()
	_ = ln.Close()

	appendLog("forward #%d bridging local <-> %s", id, targetAddr)

	errCh := make(chan error, 2)
	go func() {
		_, e := io.Copy(remoteConn, localConn)
		errCh <- e
	}()
	go func() {
		_, e := io.Copy(localConn, remoteConn)
		errCh <- e
	}()

	select {
	case <-ctx.Done():
	case <-errCh:
	}
}

//export tsnet_close_forward
func tsnet_close_forward(id C.longlong) {
	mu.Lock()
	fwd, ok := forwards[int64(id)]
	if ok {
		delete(forwards, int64(id))
	}
	mu.Unlock()

	if ok && fwd != nil {
		fwd.cancel()
		_ = fwd.listener.Close()
	}
}

//export tsnet_logout
func tsnet_logout() *C.char {
	mu.Lock()
	lc := localClient
	ctx := runCtx
	mu.Unlock()

	if lc != nil && ctx != nil {
		callCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		_ = lc.Logout(callCtx)
		cancel()
	}

	mu.Lock()
	stopLocked()
	mu.Unlock()

	return jsonCString(statusResponse{State: "Stopped"})
}

//export tsnet_stop
func tsnet_stop() {
	mu.Lock()
	stopLocked()
	mu.Unlock()
}

func stopLocked() {
	for id, fwd := range forwards {
		fwd.cancel()
		_ = fwd.listener.Close()
		delete(forwards, id)
	}
	if runCancel != nil {
		runCancel()
		runCancel = nil
	}
	if server != nil {
		_ = server.Close()
		server = nil
	}
	localClient = nil
	runCtx = nil
	lastAuthURL = ""
	loginStarted = false
}

//export tsnet_get_logs
func tsnet_get_logs() *C.char {
	logMu.Lock()
	joined := strings.Join(logRing, "\n")
	logMu.Unlock()
	return C.CString(joined)
}

func main() {}
