package main

import "testing"

func TestHello(t *testing.T) {
	if got := 1 + 1; got != 2 {
		t.Fatalf("math is broken: %d", got)
	}
}
