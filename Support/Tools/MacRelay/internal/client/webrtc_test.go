package client

import (
	"encoding/binary"
	"inchspace/macrelay/internal/protocol"
	"testing"
)

func TestAssemblyRejectsLengthOverflowOrGaps(t *testing.T) {
	frame := func(total, off uint32) []byte {
		buf := make([]byte, headerSize+1)
		binary.BigEndian.PutUint32(buf, total)
		binary.BigEndian.PutUint32(buf[4:], off)
		buf[8] = 42
		return buf
	}
	var a assembly
	for _, f := range [][]byte{nil, make([]byte, headerSize), make([]byte, frameSize+1), frame(0, 0), frame(protocol.MaxPayload+1, 0), frame(100, 7)} {
		if _, ok := a.consume(f); ok {
			t.Fatal("accepted malformed frame")
		}
	}
	if data, ok := a.consume(frame(2, 0)); !ok || data != nil {
		t.Fatal("partial payload published")
	}
	if _, ok := a.consume(frame(3, 1)); ok {
		t.Fatal("length changed during reassembly")
	}
	if _, ok := a.consume(frame(2, 0)); ok {
		t.Fatal("duplicate offset")
	}
	if data, ok := a.consume(frame(2, 1)); !ok || len(data) != 2 || data[0] != 42 || data[1] != 42 {
		t.Fatal("reassembly failed")
	}
}
