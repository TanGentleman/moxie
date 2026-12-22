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
	"strings"
	"syscall"

	"github.com/TanGentleman/pi-container/internal/backend"
	"github.com/TanGentleman/pi-container/internal/core"
	"github.com/TanGentleman/pi-container/internal/web"
)

const usage = `pic runs the Pi coding agent in a box that cannot reach your Mac or your keys.

  pic                                Pi in this folder
  pic run [-p PROFILE] [-C DIR] [PROMPT | -- PI-FLAGS...]
  pic sh  [-p PROFILE] [-C DIR] [COMMAND...]
                                     a shell, or COMMAND, in the same box
  pic allow [-p PROFILE] HOST        let boxes reach a site, running ones too
  pic ui  [-port N] [-no-open]       the GUI: boxes, egress, sessions, profiles
  pic ls                             running boxes
  pic stop BOX
  pic build [IMAGE]                  build an image now (run does it when needed)
  pic check [-p PROFILE]             prove the box is sealed and the keys work
  pic secret NAME                    store a key, read from the terminal or stdin
  pic import FILE...                 adopt Pi sessions (.jsonl) made elsewhere
  pic version

Everything pic keeps is in ~/.pic; start with config.json.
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
	verb := "run"
	if len(args) > 0 {
		verb, args = args[0], args[1:]
	}
	flags := flag.NewFlagSet("pic "+verb, flag.ContinueOnError)
	profile := flags.String("p", "default", "profile")
	dir := flags.String("C", ".", "folder to share with the box")
	port := flags.Int("port", 7433, "port of the GUI on 127.0.0.1")
	noOpen := flags.Bool("no-open", false, "do not open a browser")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0, nil
		}
		return 2, errors.New("put Pi's own flags after --, as in: pic run -- --continue")
	}
	args = flags.Args()

	c, err := core.Open(backend.Apple{CLI: "container"})
	if err != nil {
		return 1, err
	}
	stdio := backend.Stdio{In: os.Stdin, Out: os.Stdout, Err: os.Stderr, TTY: isTerminal(os.Stdin) && isTerminal(os.Stdout)}
	box := func(command []string) (int, error) {
		return withKeys(c, stdio.TTY, func() (int, error) {
			signal.Notify(make(chan os.Signal, 1), syscall.SIGINT) // not Ignore, which the child would inherit
			return c.Run(ctx, core.RunOptions{Profile: *profile, Dir: *dir, Command: command, Stdio: stdio})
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
		return withKeys(c, stdio.TTY, func() (int, error) { return c.Check(ctx, *profile, stdio) })
	case "allow":
		if len(args) != 1 {
			return 2, errors.New("usage: pic allow [-p PROFILE] HOST")
		}
		return 0, c.Allow(*profile, args[0])
	case "ui":
		return 0, serveUI(ctx, c, *port, !*noOpen)
	case "ls":
		boxes, err := c.Backend.Boxes(ctx)
		for _, b := range boxes {
			fmt.Printf("%-32s %s\n", b.Name, b.Started.Local().Format("Jan _2 15:04"))
		}
		return 0, err
	case "stop":
		if len(args) != 1 {
			return 2, errors.New("which box? see: pic ls")
		}
		return 0, c.Backend.Stop(ctx, args[0])
	case "build":
		name := "pi"
		if len(args) > 0 {
			name = args[0]
		}
		return 0, c.BuildImage(ctx, name, os.Stderr)
	case "secret":
		if len(args) != 1 {
			return 2, errors.New("usage: pic secret NAME")
		}
		value, err := readSecret(args[0])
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
	case "help", "-h", "--help":
		fmt.Print(usage)
		return 0, nil
	default:
		return 2, fmt.Errorf("unknown command %q; see: pic help", verb)
	}
}

// withKeys asks a person for each key that run turns out to need.
func withKeys(c *core.Core, tty bool, run func() (int, error)) (int, error) {
	for {
		exit, err := run()
		var missing core.MissingSecret
		if !tty || !errors.As(err, &missing) {
			return exit, err
		}
		fmt.Fprintf(os.Stderr, "pic: %s needs a key. It stays on this Mac, outside every box.\n", missing.For)
		value, readErr := readSecret(missing.Name)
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
		// By way of a private file: a URL among the arguments shows in ps.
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
func readSecret(name string) (string, error) {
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
		fmt.Fprintf(os.Stderr, "%s (Enter for none): ", name)
		stty("-echo")
		defer func() { stty("echo"); fmt.Fprintln(os.Stderr) }()
	}
	line, err := bufio.NewReader(os.Stdin).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return "", err
	}
	return strings.TrimSpace(line), nil
}
