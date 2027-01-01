package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strconv"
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

type socksProxyResponse struct {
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
	socksListener net.Listener
	socksPort     int
	socksCancel   context.CancelFunc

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

	// 开启接收子网路由（RouteAll = true，等价于 tailscale set --accept-routes），
	// 使内置浏览器和 SSH 可访问 Tailnet 节点广播的内网子网（如 192.168.x.x / 10.x.x.x）。
	go enableSubnetRoutes(ctx, lc)

	// Watch IPN bus in background to capture AuthURL promptly and auto-trigger interactive login when needed.
	go watchBus(ctx, lc, authKey != "")

	return tsnet_get_status_json()
}

func enableSubnetRoutes(ctx context.Context, lc *local.Client) {
	callCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	_, err := lc.EditPrefs(callCtx, &ipn.MaskedPrefs{
		Prefs: ipn.Prefs{
			RouteAll: true,
		},
		RouteAllSet: true,
	})
	if err != nil {
		appendLog("enable RouteAll (subnet routes) error: %v", err)
	} else {
		appendLog("RouteAll enabled (accepting Tailnet subnet routes)")
	}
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
					go enableSubnetRoutes(ctx, lc)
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

//export tsnet_ensure_socks_proxy
func tsnet_ensure_socks_proxy() *C.char {
	mu.Lock()
	if socksListener != nil && socksPort > 0 {
		port := socksPort
		mu.Unlock()
		return jsonCString(socksProxyResponse{Port: port})
	}
	parentCtx := runCtx
	if parentCtx == nil {
		parentCtx = context.Background()
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		mu.Unlock()
		return jsonCString(socksProxyResponse{Error: fmt.Sprintf("socks listen failed: %v", err)})
	}
	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		mu.Unlock()
		return jsonCString(socksProxyResponse{Error: "failed to resolve socks port"})
	}

	ctx, cancel := context.WithCancel(parentCtx)
	socksListener = ln
	socksPort = tcpAddr.Port
	socksCancel = cancel
	mu.Unlock()

	appendLog("local SOCKS5 proxy listening on 127.0.0.1:%d", tcpAddr.Port)
	go serveSocks5Loop(ctx, ln)

	return jsonCString(socksProxyResponse{Port: tcpAddr.Port})
}

func serveSocks5Loop(ctx context.Context, ln net.Listener) {
	defer func() {
		_ = ln.Close()
		mu.Lock()
		if socksListener == ln {
			socksListener = nil
			socksPort = 0
			socksCancel = nil
		}
		mu.Unlock()
	}()

	for {
		conn, err := ln.Accept()
		if err != nil {
			if !errors.Is(err, net.ErrClosed) {
				appendLog("socks5 accept error: %v", err)
			}
			return
		}
		go handleSocks5Conn(ctx, conn)
	}
}

func handleSocks5Conn(parentCtx context.Context, client net.Conn) {
	defer client.Close()
	_ = client.SetDeadline(time.Now().Add(15 * time.Second))

	// 1. Greeting: VER, NMETHODS, METHODS...
	var hdr [2]byte
	if _, err := io.ReadFull(client, hdr[:]); err != nil || hdr[0] != 0x05 {
		return
	}
	nMethods := int(hdr[1])
	if nMethods > 0 {
		methods := make([]byte, nMethods)
		if _, err := io.ReadFull(client, methods); err != nil {
			return
		}
	}
	// Reply: VER=5, METHOD=0 (NO AUTH)
	if _, err := client.Write([]byte{0x05, 0x00}); err != nil {
		return
	}

	// 2. Request: VER, CMD, RSV, ATYP, DST.ADDR, DST.PORT
	var req [4]byte
	if _, err := io.ReadFull(client, req[:]); err != nil || req[0] != 0x05 {
		return
	}
	if req[1] != 0x01 { // Only CONNECT
		_, _ = client.Write([]byte{0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	var host string
	switch req[3] {
	case 0x01: // IPv4
		var ip [4]byte
		if _, err := io.ReadFull(client, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	case 0x03: // Domain
		var lenBuf [1]byte
		if _, err := io.ReadFull(client, lenBuf[:]); err != nil {
			return
		}
		domain := make([]byte, int(lenBuf[0]))
		if _, err := io.ReadFull(client, domain); err != nil {
			return
		}
		host = string(domain)
	case 0x04: // IPv6
		var ip [16]byte
		if _, err := io.ReadFull(client, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	default:
		_, _ = client.Write([]byte{0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	var portBuf [2]byte
	if _, err := io.ReadFull(client, portBuf[:]); err != nil {
		return
	}
	port := int(binary.BigEndian.Uint16(portBuf[:]))
	targetAddr := net.JoinHostPort(host, strconv.Itoa(port))

	// Clear handshake deadline before dialing target
	_ = client.SetDeadline(time.Time{})

	remote, err := dialSmartForBrowser(parentCtx, host, targetAddr)
	if err != nil {
		appendLog("socks5 dial %s failed: %v", targetAddr, err)
		_, _ = client.Write([]byte{0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	defer remote.Close()

	// Success reply
	if _, err := client.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0}); err != nil {
		return
	}

	errCh := make(chan error, 2)
	go func() {
		_, e := io.Copy(remote, client)
		errCh <- e
	}()
	go func() {
		_, e := io.Copy(client, remote)
		errCh <- e
	}()

	select {
	case <-parentCtx.Done():
	case <-errCh:
	}
}

func dialSmartForBrowser(parentCtx context.Context, host string, targetAddr string) (net.Conn, error) {
	mu.Lock()
	srv := server
	mu.Unlock()

	dialCtx, cancel := context.WithTimeout(parentCtx, 20*time.Second)
	defer cancel()

	route := classifyBrowserHost(host)
	directDialer := &net.Dialer{Timeout: 12 * time.Second, KeepAlive: 30 * time.Second}

	switch route {
	case "tsnet":
		if srv == nil {
			return nil, errors.New("内置 Tailscale 未启动")
		}
		return srv.Dial(dialCtx, "tcp", targetAddr)
	case "tsnet_then_direct":
		if srv != nil {
			if c, err := srv.Dial(dialCtx, "tcp", targetAddr); err == nil {
				return c, nil
			}
		}
		return directDialer.DialContext(dialCtx, "tcp", targetAddr)
	default:
		return directDialer.DialContext(dialCtx, "tcp", targetAddr)
	}
}

func classifyBrowserHost(host string) string {
	lower := strings.ToLower(strings.TrimSpace(host))
	if lower == "localhost" || lower == "127.0.0.1" || lower == "::1" {
		return "direct"
	}
	if strings.HasSuffix(lower, ".ts.net") || (!strings.Contains(lower, ".") && !strings.Contains(lower, ":")) {
		return "tsnet"
	}
	if addr, err := netip.ParseAddr(lower); err == nil {
		tsV4 := netip.MustParsePrefix("100.64.0.0/10")
		tsV6 := netip.MustParsePrefix("fd7a:115c:a1e0::/48")
		if tsV4.Contains(addr) || tsV6.Contains(addr) {
			return "tsnet"
		}
		if addr.IsPrivate() {
			return "tsnet_then_direct"
		}
	}
	return "direct"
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
	if socksCancel != nil {
		socksCancel()
		socksCancel = nil
	}
	if socksListener != nil {
		_ = socksListener.Close()
		socksListener = nil
	}
	socksPort = 0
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
