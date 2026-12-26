package main

import (
	"context"
	"os"

	"inchspace/macrelay/internal/client"
)

func main() { client.Run(context.Background(), os.Stdin, os.Stdout) }
