package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"

	"github.com/TanGentleman/tan-toolchains/fleet/agent"
	"github.com/TanGentleman/tan-toolchains/fleet/core"
)

// runPiCtr is `fleetd pi-ctr [-model M] [-bin PATH] [-stop] [-- PI ARGS]`,
// the command fleetd runs once per turn of its pi-ctr harness. It runs Pi
// through pi-container/pi-ctr (in the locked VM, placeholder key) with the
// prompt read from stdin. -model defaults to $FLEET_SESSION_MODEL, the model
// chosen at spawn; -bin to $FLEET_PI_CTR_BIN, else pi-ctr on PATH. -stop
// runs `pi-ctr --stop`, which removes the session's container; fleetd runs it
// for a turn the previous fleetd left running.
func runPiCtr(args []string) int {
	fs := flag.NewFlagSet("pi-ctr", flag.ContinueOnError)
	model := fs.String("model", os.Getenv("FLEET_SESSION_MODEL"), "model id of the node's provider")
	bin := fs.String("bin", ctrBin(), "pi-ctr executable (default: $FLEET_PI_CTR_BIN, else pi-ctr on PATH)")
	stop := fs.Bool("stop", false, "remove the session's container and exit")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	env, err := ctrEnviron()
	if err != nil {
		fmt.Fprintln(os.Stderr, "fleetd pi-ctr:", err)
		return 1
	}
	stopCtr := func() error {
		cmd := exec.Command(*bin, "--stop")
		cmd.Env, cmd.Stdout, cmd.Stderr = env, os.Stderr, os.Stderr
		return cmd.Run()
	}
	if *stop {
		if err := stopCtr(); err != nil {
			fmt.Fprintln(os.Stderr, "fleetd pi-ctr -stop:", err)
			return 1
		}
		return 0
	}
	prompt, err := io.ReadAll(os.Stdin)
	if err != nil {
		fmt.Fprintln(os.Stderr, "fleetd pi-ctr:", err)
		return 1
	}
	go orphanWatch(stopCtr)
	// The node's model_url names the provider whose models -model picks from.
	provider := core.TurnConfig{ModelURL: os.Getenv("FLEET_MODEL_URL")}.Provider()
	err = agent.Run(agent.Config{Model: *model, Provider: provider, State: os.Getenv("FLEET_STATE"), Bin: *bin, Args: fs.Args(), Env: env},
		string(prompt), os.Stdout, os.Stderr)
	if err != nil {
		fmt.Fprintln(os.Stderr, "fleetd pi-ctr:", err)
		if errors.Is(err, agent.ErrSession) {
			return 3
		}
		return 1
	}
	return 0
}

// orphanWatch ends the turn when fleetd dies without stopping it (kill -9):
// fleetd starts this process as the leader of the turn's process group, so
// once the parent is gone it removes the container and kills the group, and
// nothing the dead turn started can write to the state folder or push
// later. Outside a group of its own (run by hand) it does nothing.
func orphanWatch(stopCtr func() error) {
	if syscall.Getpgrp() != os.Getpid() {
		return
	}
	parent := os.Getppid()
	for os.Getppid() == parent {
		time.Sleep(200 * time.Millisecond)
	}
	fmt.Fprintln(os.Stderr, "fleetd pi-ctr: fleetd is gone; stopping the turn")
	stopCtr()
	syscall.Kill(0, syscall.SIGKILL)
}

func ctrBin() string {
	if b := os.Getenv("FLEET_PI_CTR_BIN"); b != "" {
		return b
	}
	return "pi-ctr"
}

// ctrEnviron is pi-ctr's environment: PI_CTR_HOME, the real home where
// run.sh finds its config and checks mounts, plus ctrEnv from fleetd's.
func ctrEnviron() ([]string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return nil, err
	}
	env := []string{"PI_CTR_HOME=" + home}
	for _, k := range ctrEnv {
		if v, ok := os.LookupEnv(k); ok {
			env = append(env, k+"="+v)
		}
	}
	return env, nil
}

// piConfig reads the node config, what every turn runs with, with `pi-ctr
// --config`, which prints `run.sh config --json`. model_context is null for
// a provider and a token count for an http model_url.
func piConfig() (core.TurnConfig, error) {
	env, err := ctrEnviron()
	if err != nil {
		return core.TurnConfig{}, err
	}
	bin := ctrBin()
	cmd := exec.Command(bin, "--config")
	var stderr bytes.Buffer
	cmd.Env, cmd.Stderr = env, &stderr
	out, err := cmd.Output()
	if err != nil {
		return core.TurnConfig{}, fmt.Errorf("%s --config: %v: %s", bin, err, strings.TrimSpace(stderr.String()))
	}
	var c struct {
		V int `json:"v"`
		core.TurnConfig
	}
	if err := json.Unmarshal(out, &c); err != nil || c.V != 1 || c.Image == "" || c.Egress == "" || c.ModelURL == "" ||
		c.ModelServer() != (c.ModelContext != 0) || c.ModelContext < 0 {
		return core.TurnConfig{}, fmt.Errorf("%s --config: want {\"v\":1,\"image\",\"egress\",\"model_url\",\"model_context\"}, with model_context for an http model_url only, got %q", bin, bytes.TrimSpace(out))
	}
	return c.TurnConfig, nil
}

// pinConfig reads the node config once, when fleetd starts, and gives that
// to GET /v1/node and every turn until fleetd restarts. A turn's run.sh
// rereads machine.env, but pi-ctr overrides it with the pinned values, so
// an edit while fleetd serves changes nothing: in particular not the context
// Pi is told, which must match the model server's, sized when it started.
// A config that cannot be read stays an error until fleetd restarts.
func pinConfig(read func() (core.TurnConfig, error)) func() (core.TurnConfig, error) {
	c, err := read()
	if err != nil {
		err = fmt.Errorf("%w (read when fleetd started; fix it, then restart pic serve)", err)
	}
	return func() (core.TurnConfig, error) { return c, err }
}

// ctrEnv is what pi-ctr needs from fleetd's environment besides the
// adapter's allowlist: the turn, and how to reach run.sh's config and the
// container CLI.
var ctrEnv = []string{
	"FLEET_SID", "FLEET_STATE", "FLEET_REPO", "FLEET_BRANCH", "FLEET_BASE", "FLEET_COMMIT", "FLEET_PUSH", "FLEET_RESULT",
	"FLEET_IMAGE", "FLEET_EGRESS", "FLEET_MODEL_URL", "FLEET_MODEL_CONTEXT",
	"PIC_HOME", "PI_CONFIG_DIR", "PI_ENV_FILE", "PI_IMAGE", "PI_EGRESS", "PI_MODEL_URL", "PI_MODEL_CONTEXT", "LOCAL_MODEL_CONTEXT", "PI_EXTRA_TUNNEL", "PI_CPUS", "PI_MEMORY", "PI_CTR_MAX_FILE_BYTES", "CONTAINER_CLI",
}
