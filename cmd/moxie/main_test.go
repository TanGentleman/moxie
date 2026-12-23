package main

import (
	"slices"
	"strings"
	"testing"
)

// A -p that is overlooked would send the prompt to another profile's model.
func TestParse(t *testing.T) {
	for line, want := range map[string]string{
		"":                            "run  ",
		"-p offline":                  "run offline ",
		"run -p offline hi":           "run offline hi",
		"run -- --continue -p x":      "run  --continue|-p|x",
		"run hi -- --continue":        "run  hi|--continue",
		"run hi -- a -- b":            "run  hi|a|--|b",
		"-p offline -- --continue":    "run offline --continue",
		"sh -p offline ls -la":        "sh offline ls|-la",
		"check -p offline":            "check offline ",
		"--help":                      "help  ",
		"run hi -p offline":           "error",
		"run --continue":              "error",
		"check offline":               "error",
		"allow a.com -p offline":      "error",
		"ls -p offline":               "error",
		"stop":                        "error",
		"offline":                     "error",
		"run -p offline hi --session": "error",
	} {
		verb, o, rest, err := parse(strings.Fields(line))
		got := verb + " " + o.profile + " " + strings.Join(rest, "|")
		if err != nil {
			got = "error"
		}
		if got != want {
			t.Errorf("moxie %s: got %q, want %q", line, got, want)
		}
	}
	if _, _, rest, _ := parse([]string{"run", "two words"}); !slices.Equal(rest, []string{"two words"}) {
		t.Errorf("got %q", rest)
	}
}
