package main

import (
	"fmt"
	"os"
	"sync"
)

// main spawns a thousand goroutines and sums their results, so the smoke
// exercises the Go scheduler, futex-based synchronization, and the OS threads
// the runtime creates (all traced by the user-mode sandbox), then writes the
// sum to the output mount.
func main() {
	const n = 1000
	var wg sync.WaitGroup
	results := make([]int, n)
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			results[i] = i * 2
		}(i)
	}
	wg.Wait()

	sum := 0
	for _, v := range results {
		sum += v
	}
	msg := fmt.Sprintf("sum=%d\n", sum)
	fmt.Print(msg)
	if err := os.WriteFile("/out/result.txt", []byte(msg), 0644); err != nil {
		fmt.Fprintln(os.Stderr, "write failed:", err)
		os.Exit(1)
	}
}
