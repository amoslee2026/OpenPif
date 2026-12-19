package main

import (
	"fmt"
	"openpif/iss/internal/isa"
)

func main() {
	for _, h := range []uint16{0x2510, 0xA590, 0x3682, 0xA436, 0x2400} {
		raw, name, _, ok := isa.ExpandCompressed(h)
		fmt.Printf("%04x -> %s 0x%08x ok=%v\n", h, name, raw, ok)
	}
}
