package main

import (
	"strings"
	"testing"
)

// lines gives the output lines streamLines sends for `input`.
func lines(input string) []string {
	var got []string
	streamLines(strings.NewReader(input), func(rs ...response) {
		for _, r := range rs {
			got = append(got, *r.Output)
		}
	})
	return got
}

func TestStreamLinesTrimsCRLFAndSplitsLinesOver8KB(t *testing.T) {
	got := lines("one\r\ntwo\n" + strings.Repeat("a", 9000) + "\r\ntail")
	want := []string{"one", "two", strings.Repeat("a", 8192), strings.Repeat("a", 808), "tail"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Fatalf("got %d lines, want %d: %.40q", len(got), len(want), got)
	}
}

// A split doesn't land inside a UTF-8 character: here the byte at 8 KB is the second of an é.
func TestStreamLinesSplitsBeforeAUTF8Character(t *testing.T) {
	want := "x" + strings.Repeat("é", 5000)
	got := lines(want)
	if len(got) != 2 || len(got[0]) != 8191 || strings.Join(got, "") != want {
		t.Fatalf("got %d lines, the first %d bytes", len(got), len(got[0]))
	}
}
