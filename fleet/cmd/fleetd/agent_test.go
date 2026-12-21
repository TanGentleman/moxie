package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/TanGentleman/tan-toolchains/fleet/core"
)

// fakeCtr installs a pi-ctr that runs script and points FLEET_PI_CTR_BIN at it.
func fakeCtr(t *testing.T, script string) {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "pi-ctr")
	if err := os.WriteFile(bin, []byte("#!/bin/sh\n"+script+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("FLEET_PI_CTR_BIN", bin)
}

func TestPiConfig(t *testing.T) {
	t.Setenv("HOME", "/home/x")
	t.Setenv("PI_CONFIG_DIR", "/cfg")
	t.Setenv("OPENROUTER_API_KEY", "sk-or-v1-real")
	t.Setenv("PI_EXTRA_TUNNEL", "a.example.com")
	t.Setenv("PI_MODEL_CONTEXT", "131072")
	t.Setenv("LOCAL_MODEL_CONTEXT", "262144")
	fakeCtr(t, `[ "$1" = --config ] || exit 9
[ "$PI_CTR_HOME" = /home/x ] && [ "$PI_CONFIG_DIR" = /cfg ] && [ -z "$OPENROUTER_API_KEY" ] || exit 8
[ "$PI_EXTRA_TUNNEL" = a.example.com ] || exit 7
[ "$PI_MODEL_CONTEXT" = 131072 ] && [ "$LOCAL_MODEL_CONTEXT" = 262144 ] || exit 6
echo '{"v":1,"image":"min","tag":"pi-min:local","egress":"offline","model_url":"http://gateway:8090","model_context":131072,"source":{"image":"env"}}'`)
	c, err := piConfig()
	if err != nil {
		t.Fatal(err)
	}
	if want := (core.TurnConfig{Image: "min", Egress: "offline", ModelURL: "http://gateway:8090", ModelContext: 131072}); c != want {
		t.Fatalf("got %+v, want %+v", c, want)
	}
	fakeCtr(t, `echo '{"v":1,"image":"full","egress":"standard","model_url":"openrouter","model_context":null}'`)
	if c, err := piConfig(); err != nil || c != (core.TurnConfig{Image: "full", Egress: "standard", ModelURL: "openrouter"}) {
		t.Fatalf("openrouter: %+v %v", c, err)
	}
	fakeCtr(t, `echo '{"v":1,"image":"full","egress":"standard","model_url":"anthropic","model_context":null,"provider":{"name":"anthropic","key":"ANTHROPIC_API_KEY"}}'`)
	if c, err := piConfig(); err != nil || c != (core.TurnConfig{Image: "full", Egress: "standard", ModelURL: "anthropic"}) {
		t.Fatalf("anthropic: %+v %v", c, err)
	}
}

func TestPiConfigRefusals(t *testing.T) {
	for _, tc := range []struct{ script, want string }{
		{`echo 'run.sh: PI_IMAGE must be min, full or zig' >&2; exit 2`, `PI_IMAGE must be min, full or zig`},
		{`echo '{"v":2,"image":"min","egress":"standard","model_url":"openrouter"}'`, `want {"v":1`},
		{`echo '{"v":1,"image":"min"}'`, `want {"v":1`},
		{`echo nope`, `got "nope"`},
		{`echo '{"v":1,"image":"min","egress":"offline","model_url":"http://gateway:8090","model_context":null}'`, `model_context for an http model_url only`},
		{`echo '{"v":1,"image":"min","egress":"offline","model_url":"http://gateway:8090","model_context":-1}'`, `want {"v":1`},
		{`echo '{"v":1,"image":"min","egress":"offline","model_url":"http://gateway:8090","model_context":"65536"}'`, `want {"v":1`},
		{`echo '{"v":1,"image":"full","egress":"standard","model_url":"openrouter","model_context":65536}'`, `want {"v":1`},
		{`echo '{"v":1,"image":"full","egress":"standard","model_url":"anthropic","model_context":65536}'`, `want {"v":1`},
	} {
		fakeCtr(t, tc.script)
		if _, err := piConfig(); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: err %v, want %q", tc.script, err, tc.want)
		}
	}
}

// TestPinConfig: fleetd reads the node config once; a later change to what
// pi-ctr --config prints (an edit to machine.env) reaches neither GET
// /v1/node nor a turn until fleetd restarts, and neither does a fix to a
// config that failed at start.
func TestPinConfig(t *testing.T) {
	dir := t.TempDir()
	conf, calls := filepath.Join(dir, "conf"), filepath.Join(dir, "calls")
	write := func(s string) {
		if err := os.WriteFile(conf, []byte(s), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	fakeCtr(t, `echo >> '`+calls+`'; cat '`+conf+`'`)
	write(`{"v":1,"image":"min","egress":"offline","model_url":"http://gateway:8090","model_context":65536}`)
	get := pinConfig(piConfig)
	write(`{"v":1,"image":"full","egress":"standard","model_url":"http://gateway:8090","model_context":131072}`)
	want := core.TurnConfig{Image: "min", Egress: "offline", ModelURL: "http://gateway:8090", ModelContext: 65536}
	for range 3 {
		if c, err := get(); err != nil || c != want {
			t.Fatalf("got %+v %v, want %+v", c, err, want)
		}
	}
	if b, _ := os.ReadFile(calls); len(b) != 1 {
		t.Fatalf("pi-ctr --config ran %d times, want once", len(b))
	}

	write(`nope`)
	get = pinConfig(piConfig)
	write(`{"v":1,"image":"min","egress":"offline","model_url":"http://gateway:8090","model_context":65536}`)
	if _, err := get(); err == nil || !strings.Contains(err.Error(), "restart pic serve") {
		t.Fatalf("a config that failed at start: %v", err)
	}
}
