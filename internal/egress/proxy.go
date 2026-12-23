// Package egress is a box's only way out. A box has no network card; it has
// one Unix socket, and a Proxy answers it from the host. It answers two kinds of request:
//
//	plain http        to a service, as /NAME/... or by its host: forwarded to
//	                  its upstream, with its credential, if any, added here
//	CONNECT HOST:443  a tunnel: passed through untouched when HOST is allowed
//
// Everything else is refused, and every request is reported to Log.
package egress

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
	"net"
	"net/http"
	"net/http/httputil"
	"net/netip"
	"net/url"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

// Policy says what a box may reach.
type Policy struct {
	Profile  string              // names the policy in refusals
	Offline  bool                // Allow stays empty, so a refusal must not suggest otherwise
	Allow    []string            // tunnel hosts: "a.com", "*.a.com" or "*"
	Services map[string]Upstream // by route name
}

// Upstream is where a service's requests go and the header that proves who
// is asking. The box never sees the header.
type Upstream struct {
	URL           *url.URL
	Header, Value string
	Missing       string // a secret it needs and does not have
}

// Event is one line of a box's egress log.
type Event struct {
	Time    time.Time `json:"time"`
	Verdict string    `json:"verdict"` // allow, deny or error; end when a tunnel closes
	Host    string    `json:"host"`
	Service string    `json:"service,omitempty"`
	Request string    `json:"request"` // "CONNECT", or method and path
	Status  int       `json:"status,omitempty"`
	Detail  string    `json:"detail,omitempty"`
	// What the box sent: a service request's path, query and body so far, or
	// all that went into a tunnel, which is known when it ends.
	Sent     int64 `json:"sent,omitempty"`
	Received int64 `json:"received,omitempty"` // from a tunnel
}

type Proxy struct {
	// Policy is asked on every request, so an edit applies to running boxes.
	Policy func() (Policy, error)
	Log    func(Event)
	// Dial opens tunnels. Nil means DialPublic.
	Dial func(ctx context.Context, network, addr string) (net.Conn, error)
	// Ended closes the tunnels when it is done. Nil means never.
	Ended context.Context
}

func (p *Proxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	ev := Event{Time: time.Now().UTC(), Host: r.Host, Request: r.Method + " " + r.URL.Path}
	refuse := func(status int, verdict, why string) {
		ev.Verdict, ev.Status, ev.Detail = verdict, status, why
		p.Log(ev)
		if strings.HasPrefix(r.Header.Get("Content-Type"), "application/json") { // gh shows no other kind
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(status)
			json.NewEncoder(w).Encode(map[string]string{"message": "moxie: " + why})
			return
		}
		http.Error(w, "moxie: "+why, status)
	}
	policy, err := p.Policy()
	if err != nil {
		refuse(http.StatusForbidden, "error", err.Error())
		return
	}

	if r.Method == http.MethodConnect {
		ev.Request = "CONNECT"
		host, port, err := net.SplitHostPort(r.Host)
		ev.Host = strings.ToLower(strings.TrimSuffix(host, "."))
		switch {
		case err != nil || port != "443":
			refuse(http.StatusForbidden, "deny", "only port 443 is tunnelled, not "+r.Host)
		case policy.Offline:
			refuse(http.StatusForbidden, "deny", fmt.Sprintf("%s is refused: profile %q is offline", ev.Host, policy.Profile))
		case !Allowed(policy.Allow, ev.Host) && policy.serviceAt(ev.Host) != "":
			// Do not suggest allowing it: in a tunnel, a box can use a key of its own.
			ev.Service = policy.serviceAt(ev.Host)
			why := fmt.Sprintf("%s is reached through service %q of profile %q, not over https", ev.Host, ev.Service, policy.Profile)
			if policy.Services[ev.Service].URL.Path == "" {
				why += "; ask for http://" + ev.Host + " instead"
			}
			refuse(http.StatusForbidden, "deny", why)
		case !Allowed(policy.Allow, ev.Host):
			refuse(http.StatusForbidden, "deny", fmt.Sprintf(
				"%s is not allowed by profile %q; ask the user to run `moxie allow -p %s %s`, then retry", ev.Host, policy.Profile, policy.Profile, ev.Host))
		default:
			p.tunnel(w, r, ev, refuse)
		}
		return
	}

	name, escaped := policy.route(r)
	path, _ := url.PathUnescape(escaped)
	up, ok := policy.Services[name]
	if !ok {
		refuse(http.StatusForbidden, "deny", fmt.Sprintf("%q is not a service of profile %q; to reach a site, use https", name, policy.Profile))
		return
	}
	ev.Host, ev.Service, ev.Request = up.URL.Host, name, r.Method+" /"+path
	if up.Missing != "" {
		refuse(http.StatusForbidden, "deny", fmt.Sprintf(
			"service %q has no key; ask the user to run `moxie secret %s`, then retry", name, up.Missing))
		return
	}
	if strings.Contains("/"+path+"/", "/../") {
		refuse(http.StatusBadRequest, "deny", "path leaves the service")
		return
	}
	body := &counted{ReadCloser: r.Body}
	if r.Body != nil && r.Body != http.NoBody {
		r.Body = body
	}
	sent := func() int64 { return int64(len(r.URL.RequestURI())) + body.n.Load() }
	(&httputil.ReverseProxy{
		FlushInterval: -1,                         // model replies stream
		ErrorLog:      log.New(io.Discard, "", 0), // the terminal is Pi's
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.Out.URL.Path, pr.Out.URL.RawPath = "/"+path, "/"+escaped
			pr.SetURL(up.URL) // also sets Host
			for _, h := range []string{"Authorization", "X-Api-Key", "X-Goog-Api-Key", "Cookie"} {
				pr.Out.Header.Del(h)
			}
			if up.Header != "" {
				pr.Out.Header.Set(up.Header, up.Value)
			}
			if strings.EqualFold(up.Header, "X-Goog-Api-Key") { // Google also takes credentials here
				query := pr.Out.URL.Query()
				for _, name := range []string{"key", "access_token", "oauth_token"} {
					query.Del(name)
				}
				pr.Out.URL.RawQuery = query.Encode()
			}
		},
		ModifyResponse: func(resp *http.Response) error {
			ev.Verdict, ev.Status, ev.Sent = "allow", resp.StatusCode, sent()
			p.Log(ev)
			// GitHub redirects git from a repo's old name. Over https, git would leave the service.
			if path, ok := strings.CutPrefix(resp.Header.Get("Location"), "https://"+up.URL.Host+"/"); ok && up.URL.Path == "" {
				resp.Header.Set("Location", "http://"+up.URL.Host+"/"+path)
			}
			return nil
		},
		ErrorHandler: func(_ http.ResponseWriter, _ *http.Request, err error) {
			ev.Sent = sent()
			refuse(http.StatusBadGateway, "error", err.Error())
		},
	}).ServeHTTP(w, r)
}

// counted counts what is read of a request's body.
type counted struct {
	io.ReadCloser
	n atomic.Int64
}

func (c *counted) Read(p []byte) (int, error) {
	n, err := c.ReadCloser.Read(p)
	c.n.Add(int64(n))
	return n, err
}

// route finds the service a request is for, and the path to ask it for. Pi is
// told to use /NAME/...; git and gh ask for the service's own host.
func (p Policy) route(r *http.Request) (name, path string) {
	for _, name := range slices.Sorted(maps.Keys(p.Services)) {
		if u := p.Services[name].URL; u.Path == "" && strings.EqualFold(u.Host, r.Host) {
			return name, strings.TrimPrefix(r.URL.EscapedPath(), "/")
		}
	}
	if r.URL.IsAbs() {
		return r.Host, ""
	}
	name, path, _ = strings.Cut(strings.TrimPrefix(r.URL.EscapedPath(), "/"), "/")
	return name, path
}

// serviceAt names the service whose upstream is on host, if there is one.
func (p Policy) serviceAt(host string) string {
	for _, name := range slices.Sorted(maps.Keys(p.Services)) {
		if strings.EqualFold(p.Services[name].URL.Hostname(), host) {
			return name
		}
	}
	return ""
}

func (p *Proxy) tunnel(w http.ResponseWriter, r *http.Request, ev Event, refuse func(int, string, string)) {
	dial := p.Dial
	if dial == nil {
		dial = DialPublic
	}
	ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
	defer cancel()
	remote, err := dial(ctx, "tcp", net.JoinHostPort(ev.Host, "443"))
	if err != nil {
		refuse(http.StatusBadGateway, "error", err.Error())
		return
	}
	defer remote.Close()
	client, buf, err := http.NewResponseController(w).Hijack()
	if err != nil {
		refuse(http.StatusInternalServerError, "error", err.Error())
		return
	}
	defer client.Close()
	ev.Verdict, ev.Status = "allow", http.StatusOK
	p.Log(ev)
	if p.Ended != nil { // not r.Context(), which also ends when the box has finished sending
		defer context.AfterFunc(p.Ended, func() { client.Close(); remote.Close() })()
	}
	io.WriteString(client, "HTTP/1.1 200 Connection Established\r\n\r\n")
	// One side may finish sending and still be owed an answer.
	done := make(chan struct{})
	pipe := func(dst net.Conn, src io.Reader) int64 {
		n, _ := io.Copy(dst, src)
		if c, ok := dst.(interface{ CloseWrite() error }); ok {
			c.CloseWrite()
		}
		return n
	}
	go func() { ev.Sent = pipe(remote, buf); close(done) }()
	received := pipe(client, remote)
	<-done
	ev.Time, ev.Verdict, ev.Received = time.Now().UTC(), "end", received
	p.Log(ev)
}

// Allowed reports whether host matches a pattern: a name, "*.DOMAIN" for any
// name below it, or "*".
func Allowed(patterns []string, host string) bool {
	for _, p := range patterns {
		if p == "*" || p == host || strings.HasPrefix(p, "*.") && strings.HasSuffix(host, p[1:]) {
			return true
		}
	}
	return false
}

// notPublic lists what netip calls global unicast and is not the internet.
var notPublic = []netip.Prefix{
	netip.MustParsePrefix("100.64.0.0/10"), // carrier NAT, and Tailscale
	netip.MustParsePrefix("198.18.0.0/15"), // benchmarks
	netip.MustParsePrefix("240.0.0.0/4"),   // reserved
	netip.MustParsePrefix("64:ff9b::/96"),  // these IPv6 ranges can hold a private IPv4:
	netip.MustParsePrefix("64:ff9b:1::/48"),
	netip.MustParsePrefix("2002::/16"),
	netip.MustParsePrefix("2001::/32"),
	netip.MustParsePrefix("::/96"),
}

func public(ip netip.Addr, local []net.Addr) bool {
	ip = ip.Unmap()
	for _, a := range local {
		if n, ok := a.(*net.IPNet); ok && n.Contains(ip.AsSlice()) {
			return false
		}
	}
	return ip.IsGlobalUnicast() && !ip.IsPrivate() &&
		!slices.ContainsFunc(notPublic, func(p netip.Prefix) bool { return p.Contains(ip) })
}

// DialPublic connects to public addresses only. It checks the address after
// DNS, so an allowed name cannot point at this Mac, the LAN or the tailnet.
func DialPublic(ctx context.Context, network, addr string) (net.Conn, error) {
	local, err := net.InterfaceAddrs() // with IPv6, the LAN has public-looking addresses
	if err != nil {
		return nil, err
	}
	d := net.Dialer{Control: func(_, address string, _ syscall.RawConn) error {
		ap, err := netip.ParseAddrPort(address)
		if err != nil {
			return err
		}
		if !public(ap.Addr(), local) {
			return errors.New(ap.Addr().String() + " is not a public address; use a service for local ones")
		}
		return nil
	}}
	return d.DialContext(ctx, network, addr)
}
