package web

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"strings"
)

// openTerminal starts Pi in a new terminal window, where a person can use it.
// macOS opens a .command file in the user's terminal without asking for any
// permission.
func openTerminal(home, profile, dir, session string) error {
	if runtime.GOOS != "darwin" {
		return errors.New("opening a terminal works on macOS only; copy the command instead")
	}
	moxie, err := os.Executable()
	if err != nil {
		return err
	}
	line := []string{"env", "MOXIE_HOME=" + home, moxie, "run", "-p", profile, "-C", dir}
	if session != "" {
		line = append(line, "--", "--session", session)
	}
	for i := range line {
		line[i] = "'" + strings.ReplaceAll(line[i], "'", `'\''`) + "'"
	}
	f, err := os.CreateTemp("", "moxie-*.command")
	if err != nil {
		return err
	}
	fmt.Fprintf(f, "#!/bin/sh\nrm -f \"$0\"\nclear\nexec %s\n", strings.Join(line, " "))
	if err := errors.Join(f.Chmod(0o700), f.Close()); err != nil {
		return err
	}
	return exec.Command("open", f.Name()).Run()
}
