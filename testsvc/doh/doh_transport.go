package doh

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

// DoHEndpoints are queried by raw IP so DNS-over-HTTPS works even when system/ISP DNS is completely broken.
var DoHEndpoints = []string{
	"https://1.1.1.1/dns-query",
	"https://8.8.8.8/resolve",
}

type dohCacheEntry struct {
	ips       []string
	expiresAt time.Time
}

var (
	dohCacheMu sync.RWMutex
	dohCache   = map[string]dohCacheEntry{}
	dohClient  = &http.Client{
		Timeout: 6 * time.Second,
		Transport: &http.Transport{
			Proxy: http.ProxyFromEnvironment,
			DialContext: (&net.Dialer{
				Timeout:   5 * time.Second,
				KeepAlive: 30 * time.Second,
			}).DialContext,
			ForceAttemptHTTP2:   true,
			TLSHandshakeTimeout: 5 * time.Second,
		},
	}
)

type dohJSONResponse struct {
	Status int `json:"Status"`
	Answer []struct {
		Type int    `json:"type"`
		TTL  int    `json:"TTL"`
		Data string `json:"data"`
	} `json:"Answer"`
}

// ClearDoHCache clears cached DoH resolutions (used by tests).
func ClearDoHCache() {
	dohCacheMu.Lock()
	dohCache = map[string]dohCacheEntry{}
	dohCacheMu.Unlock()
}

// ResolveDoH resolves a hostname's A records using DoH endpoints (1.1.1.1, then 8.8.8.8) by raw IP.
func ResolveDoH(ctx context.Context, host string) ([]string, error) {
	host = strings.TrimSpace(strings.ToLower(strings.TrimSuffix(host, ".")))
	if host == "" {
		return nil, errors.New("empty host")
	}
	if ip := net.ParseIP(host); ip != nil {
		return []string{ip.String()}, nil
	}

	now := time.Now()
	dohCacheMu.RLock()
	if ent, ok := dohCache[host]; ok && now.Before(ent.expiresAt) && len(ent.ips) > 0 {
		out := append([]string(nil), ent.ips...)
		dohCacheMu.RUnlock()
		return out, nil
	}
	dohCacheMu.RUnlock()

	var lastErr error
	for _, ep := range DoHEndpoints {
		ips, ttl, err := querySingleDoH(ctx, ep, host)
		if err == nil && len(ips) > 0 {
			if ttl < 30 {
				ttl = 30
			}
			if ttl > 300 {
				ttl = 300
			}
			dohCacheMu.Lock()
			dohCache[host] = dohCacheEntry{ips: ips, expiresAt: time.Now().Add(time.Duration(ttl) * time.Second)}
			dohCacheMu.Unlock()
			return ips, nil
		}
		lastErr = err
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("doh: no A records for %s", host)
	}
	return nil, lastErr
}

func querySingleDoH(ctx context.Context, endpoint, host string) ([]string, int, error) {
	u := endpoint + "?name=" + url.QueryEscape(host) + "&type=A"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("Accept", "application/dns-json")
	resp, err := dohClient.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, 0, fmt.Errorf("doh %s: http %d", endpoint, resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if err != nil {
		return nil, 0, err
	}
	var parsed dohJSONResponse
	if err := json.Unmarshal(body, &parsed); err != nil {
		return nil, 0, err
	}
	if parsed.Status != 0 {
		return nil, 0, fmt.Errorf("doh %s: dns status %d", endpoint, parsed.Status)
	}
	var ips []string
	minTTL := 300
	for _, ans := range parsed.Answer {
		if ans.Type != 1 {
			continue
		}
		if ip := net.ParseIP(strings.TrimSpace(ans.Data)); ip != nil && ip.To4() != nil {
			ips = append(ips, ip.String())
			if ans.TTL > 0 && ans.TTL < minTTL {
				minTTL = ans.TTL
			}
		}
	}
	if len(ips) == 0 {
		return nil, 0, fmt.Errorf("doh %s: no IPv4 answers for %s", endpoint, host)
	}
	return ips, minTTL, nil
}

func isLoopbackHost(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	if h == "localhost" || h == "127.0.0.1" || h == "::1" {
		return true
	}
	if ip := net.ParseIP(h); ip != nil && ip.IsLoopback() {
		return true
	}
	return false
}

func isLoopbackURL(rawURL string) bool {
	u, err := url.Parse(rawURL)
	if err != nil {
		return false
	}
	return isLoopbackHost(u.Hostname())
}

// DialContextWithDoH dials addr using system DNS first, and on any dial error for a non-loopback
// hostname falls back to DoH (1.1.1.1 / 8.8.8.8) and dials the resolved IP directly.
func DialContextWithDoH(ctx context.Context, network, addr string) (net.Conn, error) {
	baseDialer := &net.Dialer{Timeout: 6 * time.Second, KeepAlive: 30 * time.Second}
	conn, err := baseDialer.DialContext(ctx, network, addr)
	if err == nil {
		return conn, nil
	}
	host, port, splitErr := net.SplitHostPort(addr)
	if splitErr != nil || net.ParseIP(host) != nil || isLoopbackHost(host) {
		return nil, err
	}
	return dialViaDoHOnly(ctx, network, host, port, err)
}

// DialContextDoHOnly resolves host via DoH (1.1.1.1 / 8.8.8.8) directly, bypassing system DNS.
func DialContextDoHOnly(ctx context.Context, network, addr string) (net.Conn, error) {
	host, port, splitErr := net.SplitHostPort(addr)
	if splitErr != nil || net.ParseIP(host) != nil || isLoopbackHost(host) {
		return (&net.Dialer{Timeout: 6 * time.Second, KeepAlive: 30 * time.Second}).DialContext(ctx, network, addr)
	}
	return dialViaDoHOnly(ctx, network, host, port, nil)
}

func dialViaDoHOnly(ctx context.Context, network, host, port string, origErr error) (net.Conn, error) {
	ips, dohErr := ResolveDoH(ctx, host)
	if dohErr != nil || len(ips) == 0 {
		if origErr != nil {
			return nil, fmt.Errorf("%w (doh fallback failed: %v)", origErr, dohErr)
		}
		return nil, dohErr
	}
	dialer := &net.Dialer{Timeout: 8 * time.Second, KeepAlive: 30 * time.Second}
	var lastErr error
	for _, ip := range ips {
		c, derr := dialer.DialContext(ctx, network, net.JoinHostPort(ip, port))
		if derr == nil {
			return c, nil
		}
		lastErr = derr
	}
	if lastErr != nil {
		return nil, lastErr
	}
	return nil, origErr
}

// NewSystemOnlyTransport returns an HTTP transport using system DNS with a 6s dial timeout.
func NewSystemOnlyTransport() *http.Transport {
	return &http.Transport{
		Proxy: http.ProxyFromEnvironment,
		DialContext: (&net.Dialer{
			Timeout:   6 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		ForceAttemptHTTP2:     true,
		MaxIdleConns:          32,
		IdleConnTimeout:       60 * time.Second,
		TLSHandshakeTimeout:   8 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
}

// NewDoHTransport returns an HTTP transport that falls back to DoH (1.1.1.1 / 8.8.8.8) on dial/DNS failure.
func NewDoHTransport() *http.Transport {
	return &http.Transport{
		Proxy:                 http.ProxyFromEnvironment,
		DialContext:           DialContextWithDoH,
		ForceAttemptHTTP2:     true,
		MaxIdleConns:          32,
		IdleConnTimeout:       60 * time.Second,
		TLSHandshakeTimeout:   8 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
}

// NewDoHOnlyTransport returns an HTTP transport that resolves non-loopback hosts via DoH (1.1.1.1 / 8.8.8.8) directly.
func NewDoHOnlyTransport() *http.Transport {
	return &http.Transport{
		Proxy:                 http.ProxyFromEnvironment,
		DialContext:           DialContextDoHOnly,
		ForceAttemptHTTP2:     true,
		MaxIdleConns:          32,
		IdleConnTimeout:       60 * time.Second,
		TLSHandshakeTimeout:   8 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
}
