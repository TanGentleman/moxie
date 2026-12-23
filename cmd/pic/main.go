// Command pic runs the Pi coding agent in a box: a VM with no network card,
// whose only way out is a proxy inside pic that holds the keys.
package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"slices"
	"strings"
	"syscall"

	"github.com/TanGentleman/pi-container/internal/backend"
	"github.com/TanGentleman/pi-container/internal/core"
	"github.com/TanGentleman/pi-container/internal/web"
)

const usage = `pic runs the Pi coding agent in a box: a VM with no network card and none of your keys.

  pic                                Pi in this folder
  pic run [-p PROFILE] [-C DIR] [PROMPT | -- PI-FLAGS...]
  pic sh  [-p PROFILE] [-C DIR] [COMMAND...]
                                     a shell, or COMMAND, in the same box
  pic allow [-p PROFILE] HOST        let boxes reach a site, running ones too
  pic ui  [-port N] [-no-open]       the GUI: boxes, egress, sessions, profiles
  pic ls                             running boxes
  pic stop BOX
  pic build [IMAGE]                  build an image now (run does it when needed)
  pic check [-p PROFILE]             show what a box may reach, and test that the
                                     seal holds, the keys work and models answer
  pic secret NAME                    store a key, read from the terminal or stdin;
                                     an empty one removes it
  pic import FILE...                 adopt Pi sessions (.jsonl) made elsewhere
  pic version

PROFILE is "default" unless config.json names another; "offline" reaches only a
model server on this Mac. Everything pic keeps is in ~/.pic.
`

func main() {
	// Ctrl-C belongs to the program in the box; closing the terminal ends it.
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGHUP)
	defer stop()
	exit, err := run(ctx, os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, "pic:", err)
		exit = max(exit, 1)
	}
	os.Exit(exit)
}

func run(ctx context.Context, args []string) (int, error) {
	verb, o, args, err := parse(args)
	if errors.Is(err, flag.ErrHelp) || verb == "help" {
		fmt.Print(usage)
		return 0, nil
	}
	if err != nil {
		return 2, err
	}

	c, err := core.Open(backend.Apple{CLI: "container"})
	if err != nil {
		return 1, err
	}
	stdio := backend.Stdio{In: os.Stdin, Out: os.Stdout, Err: os.Stderr, TTY: isTerminal(os.Stdin) && isTerminal(os.Stdout)}
	if o.profile == "" && (verb == "run" || verb == "sh" || verb == "check" || verb == "allow") {
		cfg, err := c.Config()
		if err != nil {
			return 1, err
		}
		o.profile = cfg.DefaultProfile()
	}
	box := func(command []string) (int, error) {
		return withKeys(c, stdio.TTY, func() (int, error) {
			signal.Notify(make(chan os.Signal, 1), syscall.SIGINT) // not Ignore, which the child would inherit
			return c.Run(ctx, core.RunOptions{Profile: o.profile, Dir: o.dir, Command: command, Stdio: stdio})
		})
	}

	switch verb {
	case "run":
		return box(append([]string{"pi"}, args...))
	case "sh":
		if len(args) == 0 {
			args = []string{"bash"}
		}
		return box(args)
	case "check":
		return withKeys(c, stdio.TTY, func() (int, error) { return c.Check(ctx, o.profile, stdio) })
	case "allow":
		return 0, c.Allow(o.profile, args[0])
	case "ui":
		return 0, serveUI(ctx, c, o.port, !o.noOpen)
	case "ls":
		boxes, err := c.Backend.Boxes(ctx)
		for _, b := range boxes {
			fmt.Printf("%-32s %s\n", b.Name, b.Started.Local().Format("Jan _2 15:04"))
		}
		return 0, err
	case "stop":
		return 0, c.Backend.Stop(ctx, args[0])
	case "build":
		name := "pi"
		if len(args) > 0 {
			name = args[0]
		}
		return 0, c.BuildImage(ctx, name, os.Stderr)
	case "secret":
		value, err := readSecret(args[0], "Enter removes it")
		if err != nil {
			return 1, err
		}
		return 0, c.SetSecret(args[0], value)
	case "import":
		for _, file := range args {
			if err := c.ImportSession(file); err != nil {
				return 1, err
			}
		}
		return 0, nil
	case "version":
		if info, ok := debug.ReadBuildInfo(); ok {
			fmt.Println("pic", info.Main.Version)
		}
		return 0, nil
	default:
		return 2, unknown(verb)
	}
}

type options struct {
	profile, dir string
	port         int
	noOpen       bool
}

func unknown(verb string) error { return fmt.Errorf("unknown command %q; see: pic help", verb) }

// parse splits a command line. It refuses what it does not understand: a -p
// that is overlooked would run on another profile, perhaps a cloud one.
func parse(args []string) (verb string, o options, rest []string, err error) {
	verb = "run"
	if len(args) > 0 && (args[0] == "-h" || args[0] == "--help") {
		return "help", o, nil, nil
	}
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		verb, args = args[0], args[1:]
	}
	flags := flag.NewFlagSet(verb, flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	least, most := 0, 0 // arguments after the flags
	switch verb {
	case "run", "sh":
		flags.StringVar(&o.profile, "p", "", "")
		flags.StringVar(&o.dir, "C", ".", "")
		most = len(args)
	case "check":
		flags.StringVar(&o.profile, "p", "", "")
	case "allow":
		flags.StringVar(&o.profile, "p", "", "")
		least, most = 1, 1
	case "ui":
		flags.IntVar(&o.port, "port", 7433, "")
		flags.BoolVar(&o.noOpen, "no-open", false, "")
	case "stop", "secret":
		least, most = 1, 1
	case "build":
		most = 1
	case "import":
		least, most = 1, len(args)
	case "ls", "version", "help":
	default:
		return verb, o, nil, unknown(verb)
	}
	var forPi []string // what follows "--", untouched
	if i := slices.Index(args, "--"); verb == "run" && i >= 0 {
		args, forPi = args[:i], args[i+1:]
	}
	piFlags := errors.New("pic's flags go before the prompt, and Pi's after --, as in: pic run -p offline -- --continue")
	if err := flags.Parse(args); err != nil {
		if verb == "run" && !errors.Is(err, flag.ErrHelp) {
			err = fmt.Errorf("%w; %w", err, piFlags)
		}
		return verb, o, nil, err
	}
	rest = flags.Args()
	if verb == "run" && slices.ContainsFunc(rest, func(arg string) bool { return strings.HasPrefix(arg, "-") }) {
		return verb, o, nil, piFlags
	}
	rest = slices.Concat(rest, forPi)
	if len(rest) < least || len(rest) > most {
		return verb, o, nil, fmt.Errorf("wrong number of arguments for pic %s; see: pic help", verb)
	}
	return verb, o, rest, nil
}

// withKeys asks a person for each key that run turns out to need.
func withKeys(c *core.Core, tty bool, run func() (int, error)) (int, error) {
	for {
		exit, err := run()
		var missing core.MissingSecret
		if !tty || !errors.As(err, &missing) {
			return exit, err
		}
		where := "It stays on this Mac, outside every box."
		if missing.InBox {
			where = "The profile puts it in the box."
		}
		fmt.Fprintf(os.Stderr, "pic: %s needs a key. %s\n", missing.For, where)
		value, readErr := readSecret(missing.Name, "Enter to cancel")
		if readErr != nil || value == "" {
			return exit, errors.Join(err, readErr)
		}
		if err := c.SetSecret(missing.Name, value); err != nil {
			return 1, err
		}
	}
}

func serveUI(ctx context.Context, c *core.Core, port int, open bool) error {
	token := rand.Text() // the GUI's password, new each time
	listener, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		return err
	}
	url := fmt.Sprintf("http://%s/#token=%s", listener.Addr(), token)
	fmt.Println("pic: " + url + "   (Ctrl-C stops the GUI, not the boxes)")
	if open && runtime.GOOS == "darwin" {
		// Open a private file, not the URL: arguments show in ps.
		page := filepath.Join(c.Home, "ui.html")
		if err := os.WriteFile(page, []byte(`<meta http-equiv="refresh" content="0; url=`+url+`">`), 0o600); err != nil {
			return err
		}
		exec.Command("open", page).Start()
	}
	context.AfterFunc(ctx, func() { listener.Close() })
	err = http.Serve(listener, web.Handler(c, token))
	if ctx.Err() != nil {
		return nil
	}
	return err
}

func isTerminal(f *os.File) bool {
	cmd := exec.Command("tty", "-s") // asks about its stdin
	cmd.Stdin = f
	return cmd.Run() == nil
}

// readSecret reads one line without echoing it.
func readSecret(name, empty string) (string, error) {
	if isTerminal(os.Stdin) {
		stty := func(mode string) {
			cmd := exec.Command("stty", mode)
			cmd.Stdin = os.Stdin
			cmd.Run()
		}
		interrupt := make(chan os.Signal, 1)
		signal.Notify(interrupt, syscall.SIGINT)
		defer signal.Stop(interrupt)
		go func() {
			<-interrupt
			stty("echo")
			os.Exit(130)
		}()
		fmt.Fprintf(os.Stderr, "%s (%s): ", name, empty)
		stty("-echo")
		defer func() { stty("echo"); fmt.Fprintln(os.Stderr) }()
	}
	line, err := bufio.NewReader(os.Stdin).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return "", err
	}
	return strings.TrimSpace(line), nil
}
