package main

import (
	"bytes"
	"io"
	"unicode/utf8"
)

// Output lines longer than this are split, so every answer line stays well under the 64 KB the
// host's reader accepts even after JSON escaping.
const outputChunk = 8 * 1024

// streamLines sends what `r` gives as lines without their CR LF, splitting any over outputChunk
// before a UTF-8 character rather than inside one, and sends all the lines one read brings at
// once. It makes no Windows calls, so its tests run on any computer.
func streamLines(r io.Reader, send func(...response)) {
	buf := make([]byte, 64*1024)
	var pending []byte
	for {
		n, err := r.Read(buf)
		pending = append(pending, buf[:n]...)
		var lines []response
		for {
			i := bytes.IndexByte(pending, '\n')
			if i >= 0 && i <= outputChunk {
				lines = append(lines, output(bytes.TrimSuffix(pending[:i], []byte("\r"))))
				pending = pending[i+1:]
			} else if len(pending) > outputChunk {
				end := outputChunk // a character takes at most four bytes, so back at most three
				for end > outputChunk-3 && !utf8.RuneStart(pending[end]) {
					end--
				}
				lines = append(lines, output(pending[:end]))
				pending = pending[end:]
			} else {
				break
			}
		}
		send(lines...)
		if err != nil {
			if len(pending) > 0 {
				send(output(bytes.TrimSuffix(pending, []byte("\r"))))
			}
			return
		}
	}
}
