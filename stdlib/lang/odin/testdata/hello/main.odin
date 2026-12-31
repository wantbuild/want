package hello

import "core:fmt"
import "core:testing"

@(test)
test_add :: proc(t: ^testing.T) {
	testing.expect_value(t, 1 + 1, 2)
}

main :: proc() {
	fmt.println("hello from odin 42")
}
