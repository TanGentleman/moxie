package egress

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"strings"
	"testing"
)

// start serves a proxy whose service "api" goes to upstream, and returns its
// URL, its policy (editable while it runs) and its log.
func start(t *testing.T, upstream http.HandlerFunc) (*url.URL, *Policy, *[]Event) {
	up := httptest.NewServer(upstream)
	t.Cleanup(up.Close)
	target, _ := url.Parse(up.URL + "/v1")
	policy := &Policy{Profile: "test", Services: map[string]Upstream{"api": {URL: target, Header: "X-Api-Key", Value: "real"}}}
	log := &[]Event{}
	srv := httptest.NewServer(&Proxy{
		Policy: func() (Policy, error) { return *policy, nil },
		Log:    func(e Event) { *log = append(*log, e) },
		Dial:   func(context.Context, string, string) (net.Conn, error) { return net.Dial("tcp", target.Host) },
	})
	t.Cleanup(srv.Close)
	u, _ := url.Parse(srv.URL)
	return u, policy, log
}

func TestServiceSwapsCredentials(t *testing.T) {
	u, _, log := start(t, func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("X-Api-Key"); got != "real" {
			t.Errorf("upstream got key %q", got)
		}
		if got := r.Header.Get("Authorization"); got != "" {
			t.Errorf("the box's own credentials went out: %q", got)
		}
		io.WriteString(w, r.URL.RequestURI())
	})
	req, _ := http.NewRequest("POST", u.String()+"/api/chat/a%2Fb?stream=1", strings.NewReader("{}"))
	req.Header.Set("Authorization", "Bearer held-by-moxie")
	req.Header.Set("X-Api-Key", "held-by-moxie")
	resp, err := http.DefaultTransport.RoundTrip(req)
	if err != nil {
		t.Fatal(err)
	}
	if body, _ := io.ReadAll(resp.Body); string(body) != "/v1/chat/a%2Fb?stream=1" {
		t.Errorf("upstream saw %s", body)
	}
	if e := (*log)[0]; e.Verdict != "allow" || e.Service != "api" || e.Request != "POST /chat/a/b" || e.Sent != int64(len("/api/chat/a%2Fb?stream=1{}")) {
		t.Errorf("logged %+v", e)
	}
}

// git and gh ask for the service's own host: git through http_proxy, gh by
// speaking plain http down the socket.
func TestServiceByHost(t *testing.T) {
	u, policy, log := start(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer real" || r.URL.Path != "/o/r" {
			t.Errorf("upstream got %s with %q", r.URL.Path, r.Header.Get("Authorization"))
		}
	})
	host := *policy.Services["api"].URL
	host.Path = ""
	policy.Services["git"] = Upstream{URL: &host, Header: "Authorization", Value: "Bearer real"}
	for _, line := range []string{"GET http://" + host.Host + "/o/r", "GET /o/r"} {
		status := raw(t, u, line+" HTTP/1.1\r\nHost: "+host.Host+"\r\nAuthorization: token held-by-moxie\r\n\r\n")
		if e := (*log)[len(*log)-1]; !strings.Contains(status, " 200") || e.Service != "git" {
			t.Errorf("%s: %q, logged %+v", line, status, e)
		}
	}
	policy.Services["git"] = Upstream{URL: &host, Missing: "TOKEN"}
	if status := raw(t, u, "GET /o/r HTTP/1.1\r\nHost: "+host.Host+"\r\n\r\n"); !strings.Contains(status, " 403") {
		t.Errorf("without its key: %q", status)
	}
}

// Google takes a key in the query too: a box must not get to use its own.
func TestServiceDropsKeysInTheQuery(t *testing.T) {
	u, policy, _ := start(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.RawQuery != "alt=sse" || r.Header.Get("X-Goog-Api-Key") != "real" {
			t.Errorf("upstream got %q with %q", r.URL.RawQuery, r.Header.Get("X-Goog-Api-Key"))
		}
	})
	policy.Services["api"] = Upstream{URL: policy.Services["api"].URL, Header: "x-goog-api-key", Value: "real"}
	for _, query := range []string{"key=mine", "%6bey=mine", "access_token=mine", "key=a&key=b"} {
		if status := raw(t, u, "GET /api/files?alt=sse&"+query+" HTTP/1.1\r\nHost: x\r\n\r\n"); !strings.Contains(status, " 200") {
			t.Errorf("%s: %q", query, status)
		}
	}
}

// A renamed repo redirects to https, where git would leave the service.
func TestRedirectStaysOnTheService(t *testing.T) {
	var to string
	u, policy, _ := start(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Location", to)
		w.WriteHeader(http.StatusMovedPermanently)
	})
	host := *policy.Services["api"].URL
	host.Path = ""
	policy.Services["git"] = Upstream{URL: &host}
	for location, want := range map[string]string{
		"https://" + host.Host + "/new/name?a=b": "http://" + host.Host + "/new/name?a=b",
		"https://elsewhere.com/x":                "https://elsewhere.com/x",
		"https://" + host.Host + ".evil.com/x":   "https://" + host.Host + ".evil.com/x",
	} {
		to = location
		req, _ := http.NewRequest("GET", u.String()+"/git/old/name", nil)
		resp, err := http.DefaultTransport.RoundTrip(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if got := resp.Header.Get("Location"); got != want {
			t.Errorf("%s became %s, want %s", location, got, want)
		}
	}
}

// A tunnel to a service's host would let a box use a key of its own there.
func TestRefusalDoesNotSuggestAllowingAService(t *testing.T) {
	u, policy, log := start(t, func(http.ResponseWriter, *http.Request) { t.Error("went out") })
	github, _ := url.Parse("https://github.com")
	policy.Services["github"] = Upstream{URL: github}
	raw(t, u, "CONNECT github.com:443 HTTP/1.1\r\nHost: github.com:443\r\n\r\n")
	if e := (*log)[0]; e.Verdict != "deny" || e.Service != "github" || strings.Contains(e.Detail, "moxie allow") {
		t.Errorf("logged %+v", e)
	}
}

func TestTunnelHalfClose(t *testing.T) {
	site, _ := net.Listen("tcp", "127.0.0.1:0")
	defer site.Close()
	go func() {
		conn, _ := site.Accept()
		io.ReadAll(conn) // answers only once the request has ended
		io.WriteString(conn, "answer")
		conn.Close()
	}()
	proxy := httptest.NewServer(&Proxy{
		Policy: func() (Policy, error) { return Policy{Allow: []string{"a.com"}}, nil },
		Log:    func(Event) {},
		Dial:   func(context.Context, string, string) (net.Conn, error) { return net.Dial("tcp", site.Addr().String()) },
	})
	defer proxy.Close()
	conn, err := net.Dial("tcp", proxy.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	io.WriteString(conn, "CONNECT a.com:443 HTTP/1.1\r\nHost: a.com:443\r\n\r\nrequest")
	conn.(*net.TCPConn).CloseWrite()
	if got, _ := io.ReadAll(conn); !strings.HasSuffix(string(got), "answer") {
		t.Errorf("got %q", got)
	}
}

// A box may send all it wants and end; the log must still say how much.
func TestTunnelLogsWhatWasSentWhenTheBoxEnds(t *testing.T) {
	site, _ := net.Listen("tcp", "127.0.0.1:0")
	defer site.Close()
	got := make(chan struct{})
	go func() { // takes it, says nothing and stays
		conn, _ := site.Accept()
		io.ReadFull(conn, make([]byte, 9000))
		close(got)
	}()
	log := make(chan Event, 2)
	ended, end := context.WithCancel(t.Context())
	proxy := httptest.NewServer(&Proxy{
		Ended:  ended,
		Policy: func() (Policy, error) { return Policy{Allow: []string{"a.com"}}, nil },
		Log:    func(e Event) { log <- e },
		Dial:   func(context.Context, string, string) (net.Conn, error) { return net.Dial("tcp", site.Addr().String()) },
	})
	defer proxy.Close()
	conn, err := net.Dial("tcp", proxy.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	io.WriteString(conn, "CONNECT a.com:443 HTTP/1.1\r\nHost: a.com:443\r\n\r\n"+strings.Repeat("a", 9000))
	<-got
	end()
	if e := <-log; e.Verdict != "allow" {
		t.Errorf("%+v", e)
	}
	if e := <-log; e.Verdict != "end" || e.Host != "a.com" || e.Sent != 9000 {
		t.Errorf("%+v", e)
	}
}

func TestRefusals(t *testing.T) {
	u, _, log := start(t, func(http.ResponseWriter, *http.Request) { t.Error("a refused request went out") })
	for _, request := range []string{
		"GET /other/x HTTP/1.1\r\nHost: x\r\n\r\n",                      // unknown service
		"GET /api/../admin HTTP/1.1\r\nHost: x\r\n\r\n",                 // leaves the service
		"GET /api/%2e%2e/admin HTTP/1.1\r\nHost: x\r\n\r\n",             // the same, encoded
		"GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n", // plain http
		"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n",
		"CONNECT example.com:22 HTTP/1.1\r\nHost: example.com:22\r\n\r\n",
	} {
		*log = nil
		if status := raw(t, u, request); !strings.Contains(status, " 4") {
			t.Errorf("%q answered %q", request, status)
		}
		if len(*log) != 1 || (*log)[0].Verdict != "deny" {
			t.Errorf("%q logged %+v", request, *log)
		}
	}
}

func TestOfflineRefusesEvenWhatIsAllowed(t *testing.T) {
	u, policy, log := start(t, func(http.ResponseWriter, *http.Request) { t.Error("went out") })
	policy.Offline, policy.Allow = true, []string{"*"}
	if status := raw(t, u, "CONNECT a.com:443 HTTP/1.1\r\nHost: a.com:443\r\n\r\n"); !strings.Contains(status, " 403") {
		t.Errorf("answered %q", status)
	}
	if d := (*log)[0].Detail; strings.Contains(d, "moxie allow") {
		t.Errorf("suggests opening the seal: %s", d)
	}
}

func TestTunnelFollowsPolicy(t *testing.T) {
	site := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { io.WriteString(w, "hello") }))
	defer site.Close()
	policy := Policy{}
	proxy := httptest.NewServer(&Proxy{
		Policy: func() (Policy, error) { return policy, nil },
		Log:    func(Event) {},
		Dial: func(context.Context, string, string) (net.Conn, error) {
			return net.Dial("tcp", site.Listener.Addr().String())
		},
	})
	defer proxy.Close()
	proxyURL, _ := url.Parse(proxy.URL)
	client := site.Client() // trusts the site, whose certificate is for example.com
	client.Transport.(*http.Transport).Proxy = http.ProxyURL(proxyURL)

	if _, err := client.Get("https://example.com/"); err == nil {
		t.Error("reached a site that is not allowed")
	}
	policy.Allow = []string{"example.com"}
	resp, err := client.Get("https://example.com/")
	if err != nil {
		t.Fatal(err)
	}
	if body, _ := io.ReadAll(resp.Body); string(body) != "hello" {
		t.Errorf("got %q", body)
	}
}

func TestAllowed(t *testing.T) {
	for _, c := range []struct {
		pattern, host string
		want          bool
	}{
		{"a.com", "a.com", true}, {"a.com", "b.a.com", false}, {"a.com", "xa.com", false},
		{"*.a.com", "b.a.com", true}, {"*.a.com", "a.com", false}, {"*.a.com", "xa.com", false},
		{"*", "anything.org", true},
	} {
		if Allowed([]string{c.pattern}, c.host) != c.want {
			t.Errorf("%s with %s: want %v", c.pattern, c.host, c.want)
		}
	}
}

func TestPublic(t *testing.T) {
	_, lan, _ := net.ParseCIDR("2001:db8:1::/64")
	for ip, want := range map[string]bool{
		"1.1.1.1": true, "2606:4700::1111": true, "2001:db8:1::5": false, "64:ff9b::a00:1": false, "2002:a00:1::": false, "::10.0.0.1": false, "240.0.0.1": false,
		"127.0.0.1": false, "192.168.1.1": false, "10.0.0.1": false, "169.254.1.1": false, "100.100.100.100": false,
		"0.0.0.0": false, "::1": false, "fd00::1": false, "fe80::1": false, "::ffff:127.0.0.1": false,
	} {
		if public(netip.MustParseAddr(ip), []net.Addr{lan}) != want {
			t.Errorf("%s: want %v", ip, want)
		}
	}
	if _, err := DialPublic(t.Context(), "tcp", "localhost:443"); err == nil || !strings.Contains(err.Error(), "not a public address") {
		t.Errorf("a name for this machine: %v", err)
	}
}

func raw(t *testing.T, u *url.URL, request string) (statusLine string) {
	conn, err := net.Dial("tcp", u.Host)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	io.WriteString(conn, request)
	buf := make([]byte, 200)
	n, _ := conn.Read(buf)
	line, _, _ := strings.Cut(string(buf[:n]), "\r\n")
	return line
}
