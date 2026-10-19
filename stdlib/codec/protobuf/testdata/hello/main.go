package main

import (
	"fmt"

	"example.com/hello/hellopb"
)

func main() {
	var c hellopb.GreeterClient = hellopb.NewGreeterClient(nil)
	var t hellopb.TwirpServer = hellopb.NewGreeterServer(nil)
	var p hellopb.Greeter = hellopb.NewGreeterProtobufClient("http://localhost", nil)
	_, _, _ = c, t, p
	fmt.Println((&hellopb.HelloRequest{Name: "want"}).GetName())
}
