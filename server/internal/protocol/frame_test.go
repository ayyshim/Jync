package protocol

import (
	"bytes"
	"testing"
)

func TestWireFrameEncodeDecodeAndRead(t *testing.T) {
	in := WireFrame{
		Channel:  ChanInput,
		Type:     0x10,
		Sequence: 42,
		Payload:  []byte{0xFF, 0xF4, 0x00, 0x18},
	}
	encoded := in.Encode()
	if len(encoded) != HeaderSize+4 {
		t.Fatalf("expected %d bytes, got %d", HeaderSize+4, len(encoded))
	}

	got, err := DecodeFrame(encoded)
	if err != nil {
		t.Fatalf("DecodeFrame failed: %v", err)
	}
	if got.Channel != in.Channel || got.Type != in.Type || got.Sequence != in.Sequence || !bytes.Equal(got.Payload, in.Payload) {
		t.Fatalf("decoded mismatch: got %+v want %+v", got, in)
	}

	readGot, err := ReadFrame(bytes.NewReader(encoded))
	if err != nil {
		t.Fatalf("ReadFrame failed: %v", err)
	}
	if !bytes.Equal(readGot.Payload, in.Payload) {
		t.Fatalf("ReadFrame payload mismatch")
	}
}

func TestUDPPacketRoundTrip(t *testing.T) {
	var tok [UDPTokenLen]byte
	copy(tok[:], []byte{1, 2, 3, 4, 5, 6, 7, 8})
	frame := WireFrame{
		Channel:  ChanInput,
		Type:     0x10,
		Sequence: 9,
		Payload:  []byte{0x00, 0x05, 0xFF, 0xFB},
	}
	pkt := EncodeUDPPacket(tok, frame)
	gotTok, gotFrame, err := DecodeUDPPacket(pkt)
	if err != nil {
		t.Fatalf("DecodeUDPPacket failed: %v", err)
	}
	if gotTok != tok {
		t.Fatalf("token mismatch: got %x want %x", gotTok, tok)
	}
	if gotFrame.Channel != frame.Channel || gotFrame.Type != frame.Type || !bytes.Equal(gotFrame.Payload, frame.Payload) {
		t.Fatalf("frame mismatch: got %+v want %+v", gotFrame, frame)
	}
}
