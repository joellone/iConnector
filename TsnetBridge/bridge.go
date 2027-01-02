package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

type statusResponse struct {
	State       string     `json:"state"`
	AuthURL     string     `json:"authURL,omitempty"`
	SelfIP      string     `json:"selfIP,omitempty"`
	SelfRelay   string     `json:"selfRelay,omitempty"`
	Hostname    string     `json:"hostname,omitempty"`
	TailnetName string     `json:"tailnetName,omitempty"`
	LoginName   string     `json:"loginName,omitempty"`
	Error       string     `json:"error,omitempty"`
	Peers       []peerInfo `json:"peers,omitempty"`
}

type peerInfo struct {
	HostName string `json:"hostName"`
	DNSName  string `json:"dnsName"`
	IP       string `json:"ip"`
	OS       string `json:"os"`
	Online   bool   `json:"online"`
	Active   bool   `json:"active"`
	CurAddr  string `json:"curAddr,omitempty"`
	Relay    string `json:"relay,omitempty"`
	RxBytes  int64  `json:"rxBytes,omitempty"`
	TxBytes  int64  `json:"txBytes,omitempty"`
}

type pingPeerResponse struct {
	Direct    bool   `json:"direct"`
	Endpoint  string `json:"endpoint,omitempty"`
	DERP      string `json:"derp,omitempty"`
	LatencyMs int    `json:"latencyMs,omitempty"`
	Error     string `json:"error,omitempty"`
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

	routeAllApplied atomic.Bool
	proxyConnCount  atomic.Int64
	proxyStatsMu    sync.Mutex
	proxyLastTarget string
	proxyLastResult string

	logMu   sync.Mutex
	logRing []string
)

func recordProxyResult(target, result string) {
	proxyStatsMu.Lock()
	proxyLastTarget = target
	proxyLastResult = result
	proxyStatsMu.Unlock()
}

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
	routeAllApplied.Store(false)
	mu.Unlock()

	appendLog("tsnet server started (hostname=%s)", hostname)

	// 同步开启接收子网路由（RouteAll = true，等价于 tailscale set --accept-routes），
	// 使内置浏览器和 SSH 可访问 Tailnet 节点广播的内网子网（如 192.168.x.x / 10.x.x.x）。
	enableSubnetRoutes(ctx, lc)

	// Watch IPN bus in background to capture AuthURL promptly and auto-trigger interactive login when needed.
	go watchBus(ctx, lc, authKey != "")

	return tsnet_get_status_json()
}

func enableSubnetRoutes(ctx context.Context, lc *local.Client) {
	if lc == nil || ctx == nil {
		return
	}
	callCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	prefs, err := lc.EditPrefs(callCtx, &ipn.MaskedPrefs{
		Prefs: ipn.Prefs{
			RouteAll: true,
		},
		RouteAllSet: true,
	})
	if err != nil {
		appendLog("enable RouteAll (subnet routes) error: %v", err)
	} else {
		routeAllApplied.Store(prefs != nil && prefs.RouteAll)
		appendLog("RouteAll applied: %v (accepting Tailnet subnet routes)", prefs != nil && prefs.RouteAll)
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
		resp.SelfRelay = st.Self.Relay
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
				Active:   p.Active,
				CurAddr:  p.CurAddr,
				Relay:    p.Relay,
				RxBytes:  p.RxBytes,
				TxBytes:  p.TxBytes,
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

	appendLog("local dual-protocol proxy (HTTP CONNECT + SOCKS5) listening on 127.0.0.1:%d", tcpAddr.Port)
	go serveProxyLoop(ctx, ln)

	return jsonCString(socksProxyResponse{Port: tcpAddr.Port})
}

func serveProxyLoop(ctx context.Context, ln net.Listener) {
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
				appendLog("proxy accept error: %v", err)
			}
			return
		}
		go handleProxyConn(ctx, conn)
	}
}

func handleProxyConn(parentCtx context.Context, client net.Conn) {
	defer client.Close()
	proxyConnCount.Add(1)
	_ = client.SetDeadline(time.Now().Add(15 * time.Second))

	br := bufio.NewReader(client)
	firstByte, err := br.Peek(1)
	if err != nil {
		return
	}

	if firstByte[0] == 0x05 {
		handleSocks5Conn(parentCtx, client, br)
	} else {
		handleHTTPProxyConn(parentCtx, client, br)
	}
}

func relayBidirectional(ctx context.Context, a, b net.Conn) {
	type closeWriter interface {
		CloseWrite() error
	}

	var wg sync.WaitGroup
	wg.Add(2)

	copyDir := func(dst, src net.Conn) {
		defer wg.Done()
		_, _ = io.Copy(dst, src)
		if cw, ok := dst.(closeWriter); ok {
			_ = cw.CloseWrite()
		}
	}

	go copyDir(b, a)
	go copyDir(a, b)

	done := make(chan struct{})
	go func() {
		wg.Wait()
		close(done)
	}()

	select {
	case <-ctx.Done():
	case <-done:
	}
}

type bufferedConn struct {
	net.Conn
	r *bufio.Reader
}

func (bc *bufferedConn) Read(p []byte) (int, error) {
	return bc.r.Read(p)
}

func (bc *bufferedConn) CloseWrite() error {
	if cw, ok := bc.Conn.(interface{ CloseWrite() error }); ok {
		return cw.CloseWrite()
	}
	return nil
}

func handleHTTPProxyConn(parentCtx context.Context, client net.Conn, br *bufio.Reader) {
	req, err := http.ReadRequest(br)
	if err != nil {
		appendLog("http proxy read request error: %v", err)
		return
	}

	_ = client.SetDeadline(time.Time{})

	if strings.EqualFold(req.Method, http.MethodConnect) {
		targetAddr := req.Host
		if !strings.Contains(targetAddr, ":") {
			targetAddr = net.JoinHostPort(targetAddr, "443")
		}
		host, _, err := net.SplitHostPort(targetAddr)
		if err != nil {
			host = targetAddr
		}

		start := time.Now()
		remote, routeUsed, err := dialSmartForBrowser(parentCtx, host, targetAddr)
		if err != nil {
			msg := fmt.Sprintf("CONNECT %s failed (%s, %dms): %v", targetAddr, routeUsed, time.Since(start).Milliseconds(), err)
			appendLog("proxy %s", msg)
			recordProxyResult(targetAddr, msg)
			_, _ = io.WriteString(client, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
			return
		}
		defer remote.Close()

		okMsg := fmt.Sprintf("CONNECT %s ok via %s (%dms)", targetAddr, routeUsed, time.Since(start).Milliseconds())
		appendLog("proxy %s", okMsg)
		recordProxyResult(targetAddr, okMsg)

		if _, err := io.WriteString(client, "HTTP/1.1 200 Connection Established\r\n\r\n"); err != nil {
			return
		}

		var wrappedClient net.Conn = client
		if br.Buffered() > 0 {
			wrappedClient = &bufferedConn{Conn: client, r: br}
		}
		relayBidirectional(parentCtx, wrappedClient, remote)
		return
	}

	// Plain HTTP forward proxy fallback (e.g. GET http://host/path HTTP/1.1)
	hostPort := req.URL.Host
	if hostPort == "" {
		hostPort = req.Host
	}
	if hostPort == "" {
		_, _ = io.WriteString(client, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
		return
	}
	targetAddr := hostPort
	if !strings.Contains(targetAddr, ":") {
		if strings.EqualFold(req.URL.Scheme, "https") {
			targetAddr = net.JoinHostPort(targetAddr, "443")
		} else {
			targetAddr = net.JoinHostPort(targetAddr, "80")
		}
	}
	host, _, err := net.SplitHostPort(targetAddr)
	if err != nil {
		host = hostPort
	}

	start := time.Now()
	remote, routeUsed, err := dialSmartForBrowser(parentCtx, host, targetAddr)
	if err != nil {
		msg := fmt.Sprintf("HTTP %s %s failed (%s, %dms): %v", req.Method, targetAddr, routeUsed, time.Since(start).Milliseconds(), err)
		appendLog("proxy %s", msg)
		recordProxyResult(targetAddr, msg)
		_, _ = io.WriteString(client, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
		return
	}
	defer remote.Close()

	okMsg := fmt.Sprintf("HTTP %s %s ok via %s (%dms)", req.Method, targetAddr, routeUsed, time.Since(start).Milliseconds())
	appendLog("proxy %s", okMsg)
	recordProxyResult(targetAddr, okMsg)

	req.Header.Del("Proxy-Connection")
	req.Header.Del("Proxy-Authorization")
	req.RequestURI = ""
	req.URL.Scheme = ""
	req.URL.Host = ""
	if err := req.Write(remote); err != nil {
		return
	}

	var wrappedClient net.Conn = client
	if br.Buffered() > 0 {
		wrappedClient = &bufferedConn{Conn: client, r: br}
	}
	relayBidirectional(parentCtx, wrappedClient, remote)
}

func handleSocks5Conn(parentCtx context.Context, client net.Conn, br *bufio.Reader) {
	// 1. Greeting: VER, NMETHODS, METHODS...
	var hdr [2]byte
	if _, err := io.ReadFull(br, hdr[:]); err != nil || hdr[0] != 0x05 {
		return
	}
	nMethods := int(hdr[1])
	if nMethods > 0 {
		methods := make([]byte, nMethods)
		if _, err := io.ReadFull(br, methods); err != nil {
			return
		}
	}
	// Reply: VER=5, METHOD=0 (NO AUTH)
	if _, err := client.Write([]byte{0x05, 0x00}); err != nil {
		return
	}

	// 2. Request: VER, CMD, RSV, ATYP, DST.ADDR, DST.PORT
	var req [4]byte
	if _, err := io.ReadFull(br, req[:]); err != nil || req[0] != 0x05 {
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
		if _, err := io.ReadFull(br, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	case 0x03: // Domain
		var lenBuf [1]byte
		if _, err := io.ReadFull(br, lenBuf[:]); err != nil {
			return
		}
		domain := make([]byte, int(lenBuf[0]))
		if _, err := io.ReadFull(br, domain); err != nil {
			return
		}
		host = string(domain)
	case 0x04: // IPv6
		var ip [16]byte
		if _, err := io.ReadFull(br, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	default:
		_, _ = client.Write([]byte{0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	var portBuf [2]byte
	if _, err := io.ReadFull(br, portBuf[:]); err != nil {
		return
	}
	port := int(binary.BigEndian.Uint16(portBuf[:]))
	targetAddr := net.JoinHostPort(host, strconv.Itoa(port))

	// Clear handshake deadline before dialing target
	_ = client.SetDeadline(time.Time{})

	start := time.Now()
	remote, routeUsed, err := dialSmartForBrowser(parentCtx, host, targetAddr)
	if err != nil {
		msg := fmt.Sprintf("SOCKS5 %s failed (%s, %dms): %v", targetAddr, routeUsed, time.Since(start).Milliseconds(), err)
		appendLog("proxy %s", msg)
		recordProxyResult(targetAddr, msg)
		_, _ = client.Write([]byte{0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	defer remote.Close()

	okMsg := fmt.Sprintf("SOCKS5 %s ok via %s (%dms)", targetAddr, routeUsed, time.Since(start).Milliseconds())
	appendLog("proxy %s", okMsg)
	recordProxyResult(targetAddr, okMsg)

	// Success reply
	if _, err := client.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0}); err != nil {
		return
	}

	var wrappedClient net.Conn = client
	if br.Buffered() > 0 {
		wrappedClient = &bufferedConn{Conn: client, r: br}
	}
	relayBidirectional(parentCtx, wrappedClient, remote)
}

func dialSmartForBrowser(parentCtx context.Context, host string, targetAddr string) (net.Conn, string, error) {
	mu.Lock()
	srv := server
	lc := localClient
	ctx := runCtx
	mu.Unlock()

	route := classifyBrowserHost(host)
	directDialer := &net.Dialer{Timeout: 8 * time.Second, KeepAlive: 30 * time.Second}

	if (route == "tsnet" || route == "tsnet_then_direct") && srv != nil && lc != nil && !routeAllApplied.Load() {
		enableSubnetRoutes(ctx, lc)
	}

	switch route {
	case "tsnet":
		if srv == nil {
			return nil, "tsnet(not-started)", errors.New("内置 Tailscale 未启动")
		}
		tsCtx, cancel := context.WithTimeout(parentCtx, 22*time.Second)
		defer cancel()
		c, err := srv.Dial(tsCtx, "tcp", targetAddr)
		return c, "tsnet", err

	case "tsnet_then_direct":
		var tsErr error
		if srv != nil {
			tsCtx, cancel := context.WithTimeout(parentCtx, 18*time.Second)
			c, err := srv.Dial(tsCtx, "tcp", targetAddr)
			cancel()
			if err == nil {
				return c, "tsnet(subnet)", nil
			}
			tsErr = err
			appendLog("tsnet subnet dial %s failed: %v; falling back to direct", targetAddr, err)
		}
		dirCtx, cancel := context.WithTimeout(parentCtx, 6*time.Second)
		defer cancel()
		c, dirErr := directDialer.DialContext(dirCtx, "tcp", targetAddr)
		if dirErr == nil {
			return c, "direct(fallback)", nil
		}
		if tsErr != nil {
			return nil, "tsnet+direct", fmt.Errorf("tsnet: %v | direct: %v", tsErr, dirErr)
		}
		return nil, "direct", dirErr

	default:
		dirCtx, cancel := context.WithTimeout(parentCtx, 12*time.Second)
		defer cancel()
		c, err := directDialer.DialContext(dirCtx, "tcp", targetAddr)
		return c, "direct", err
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

//export tsnet_ping_peer
func tsnet_ping_peer(ipC *C.char) *C.char {
	ipStr := strings.TrimSpace(C.GoString(ipC))
	addr, err := netip.ParseAddr(ipStr)
	if err != nil {
		return jsonCString(pingPeerResponse{Error: "无效的 Tailscale IP"})
	}

	mu.Lock()
	lc := localClient
	ctx := runCtx
	mu.Unlock()

	if lc == nil || ctx == nil {
		return jsonCString(pingPeerResponse{Error: "内置 Tailscale 未启动"})
	}

	// 最多发送 3 次 DISCO Ping，既测速又主动触发 NAT 打洞；一旦打洞直连立即返回
	var lastResp pingPeerResponse
	for attempt := 0; attempt < 3; attempt++ {
		callCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
		res, pingErr := lc.Ping(callCtx, addr, tailcfg.PingDisco)
		cancel()
		if pingErr != nil {
			lastResp = pingPeerResponse{Error: pingErr.Error()}
			continue
		}
		if res.Err != "" {
			lastResp = pingPeerResponse{Error: res.Err}
			continue
		}
		ms := int(res.LatencySeconds * 1000)
		if res.Endpoint != "" {
			appendLog("ping %s -> DIRECT %s (%dms)", ipStr, res.Endpoint, ms)
			return jsonCString(pingPeerResponse{
				Direct:    true,
				Endpoint:  res.Endpoint,
				LatencyMs: ms,
			})
		}
		derpCode := res.DERPRegionCode
		if derpCode == "" && res.DERPRegionID > 0 {
			derpCode = fmt.Sprintf("derp-%d", res.DERPRegionID)
		}
		lastResp = pingPeerResponse{
			Direct:    false,
			DERP:      derpCode,
			LatencyMs: ms,
		}
		// 给后台 UDP 打洞一点收敛时间，再尝试下一次探测
		if attempt < 2 {
			select {
			case <-ctx.Done():
				return jsonCString(lastResp)
			case <-time.After(450 * time.Millisecond):
			}
		}
	}

	if lastResp.Error == "" {
		appendLog("ping %s -> DERP(%s) (%dms)", ipStr, lastResp.DERP, lastResp.LatencyMs)
	}
	return jsonCString(lastResp)
}

//export tsnet_diagnose_url
func tsnet_diagnose_url(urlC *C.char) *C.char {
	rawURL := strings.TrimSpace(C.GoString(urlC))
	var b strings.Builder

	mu.Lock()
	srv := server
	lc := localClient
	ctx := runCtx
	pPort := socksPort
	mu.Unlock()

	proxyStatsMu.Lock()
	lastTarget := proxyLastTarget
	lastResult := proxyLastResult
	proxyStatsMu.Unlock()

	fmt.Fprintf(&b, "LocalProxyPort: %d\n", pPort)
	fmt.Fprintf(&b, "ProxyHitCount: %d\n", proxyConnCount.Load())
	if lastTarget != "" {
		fmt.Fprintf(&b, "LastProxyReq: %s -> %s\n", lastTarget, lastResult)
	}

	if srv == nil || lc == nil || ctx == nil {
		b.WriteString("tsnet: NOT STARTED\n")
		return C.CString(b.String())
	}

	callCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	prefs, pErr := lc.GetPrefs(callCtx)
	st, sErr := lc.Status(callCtx)
	cancel()

	if pErr != nil {
		fmt.Fprintf(&b, "PrefsError: %v\n", pErr)
	} else if prefs != nil {
		fmt.Fprintf(&b, "Prefs.RouteAll: %v\n", prefs.RouteAll)
	}

	if sErr != nil {
		fmt.Fprintf(&b, "StatusError: %v\n", sErr)
	} else if st != nil {
		selfIP := ""
		if st.Self != nil && len(st.Self.TailscaleIPs) > 0 {
			selfIP = st.Self.TailscaleIPs[0].String()
		}
		fmt.Fprintf(&b, "BackendState: %s | SelfIP: %s\n", st.BackendState, selfIP)
		var routes []string
		for _, p := range st.Peer {
			if p == nil || p.PrimaryRoutes == nil || p.PrimaryRoutes.IsNil() {
				continue
			}
			for _, r := range p.PrimaryRoutes.All() {
				routes = append(routes, fmt.Sprintf("%s via %s(online=%v)", r.String(), p.HostName, p.Online))
			}
		}
		if len(routes) == 0 {
			b.WriteString("SubnetRoutes: (none visible)\n")
		} else {
			fmt.Fprintf(&b, "SubnetRoutes: %s\n", strings.Join(routes, ", "))
		}
	}

	if rawURL != "" {
		if !strings.Contains(rawURL, "://") {
			rawURL = "http://" + rawURL
		}
		parsed, err := url.Parse(rawURL)
		if err != nil {
			fmt.Fprintf(&b, "URLParseError: %v\n", err)
		} else {
			host := parsed.Hostname()
			port := parsed.Port()
			if port == "" {
				if strings.EqualFold(parsed.Scheme, "https") {
					port = "443"
				} else {
					port = "80"
				}
			}
			targetAddr := net.JoinHostPort(host, port)
			fmt.Fprintf(&b, "Target: %s (classify=%s)\n", targetAddr, classifyBrowserHost(host))

			// Direct tsnet TCP dial test
			t0 := time.Now()
			dCtx, dCancel := context.WithTimeout(ctx, 12*time.Second)
			conn, dErr := srv.Dial(dCtx, "tcp", targetAddr)
			dCancel()
			if dErr != nil {
				fmt.Fprintf(&b, "tsnet TCP Dial: FAIL (%dms) %v\n", time.Since(t0).Milliseconds(), dErr)
			} else {
				_ = conn.Close()
				fmt.Fprintf(&b, "tsnet TCP Dial: OK (%dms)\n", time.Since(t0).Milliseconds())

				// Live HTTP probe via tsnet
				t1 := time.Now()
				hc := &http.Client{
					Timeout: 10 * time.Second,
					Transport: &http.Transport{
						DialContext: func(c context.Context, network, addr string) (net.Conn, error) {
							return srv.Dial(c, network, addr)
						},
						TLSClientConfig: &tls.Config{InsecureSkipVerify: true},
					},
					CheckRedirect: func(req *http.Request, via []*http.Request) error {
						return http.ErrUseLastResponse
					},
				}
				resp, hErr := hc.Get(parsed.String())
				if hErr != nil {
					fmt.Fprintf(&b, "tsnet HTTP GET: FAIL (%dms) %v\n", time.Since(t1).Milliseconds(), hErr)
				} else {
					loc := resp.Header.Get("Location")
					_ = resp.Body.Close()
					if loc != "" {
						fmt.Fprintf(&b, "tsnet HTTP GET: %s (%dms) -> Location: %s\n", resp.Status, time.Since(t1).Milliseconds(), loc)
					} else {
						fmt.Fprintf(&b, "tsnet HTTP GET: %s (%dms)\n", resp.Status, time.Since(t1).Milliseconds())
					}
				}
			}
		}
	}

	return C.CString(b.String())
}

//export tsnet_get_logs
func tsnet_get_logs() *C.char {
	logMu.Lock()
	joined := strings.Join(logRing, "\n")
	logMu.Unlock()
	return C.CString(joined)
}

func main() {}
