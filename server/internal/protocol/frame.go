package protocol

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

const (
	Magic0          byte   = 0x4A // 'J'
	Magic1          byte   = 0x59 // 'Y'
	HeaderSize      int    = 12
	MaxPayloadBytes uint32 = 16 * 1024 * 1024

	// Direct LAN UDP packet prefix: "JU" + 8-byte session token + WireFrame
	UDPMagic0       byte = 0x4A // 'J'
	UDPMagic1       byte = 0x55 // 'U'
	UDPTokenLen     int  = 8
	UDPPrefixSize   int  = 2 + UDPTokenLen
)

const (
	ChanControl         byte = 0x01
	ChanScreenVideo     byte = 0x02
	ChanCameraVideo     byte = 0x03
	ChanNotifications   byte = 0x04
	ChanInput           byte = 0x05
	ChanMacDisplayVideo byte = 0x06
)

const (
	CtrlHello              byte = 0x01
	CtrlPing               byte = 0x02
	CtrlPong               byte = 0x03
	CtrlLanConfig          byte = 0x04
	CtrlAppCatalogReq      byte = 0x10
	CtrlAppCatalogRes      byte = 0x11
	CtrlLaunchApp          byte = 0x12
	CtrlScreenStart        byte = 0x13
	CtrlScreenStop         byte = 0x14
	CtrlScreenKeyframe     byte = 0x15
	CtrlForegroundApp      byte = 0x16
	CtrlCameraStart        byte = 0x20
	CtrlCameraStop         byte = 0x21
	CtrlCameraControl      byte = 0x22
	CtrlCameraState        byte = 0x23
	CtrlClipboardSync      byte = 0x30
	CtrlDeckState          byte = 0x40
	CtrlDeckAction         byte = 0x41
	CtrlMacDisplayStart    byte = 0x50
	CtrlMacDisplayStop     byte = 0x51
	CtrlMacDisplayState    byte = 0x52
	CtrlMacDisplayKeyframe byte = 0x53
)

var (
	ErrInvalidMagic    = errors.New("invalid jync frame magic")
	ErrPayloadTooLarge = errors.New("jync payload exceeds maximum limit")
	ErrInvalidUDPPkt   = errors.New("invalid jync udp packet")
)

// WireFrame matches protocol/README.md (12-byte big-endian header + payload).
type WireFrame struct {
	Channel  byte
	Type     byte
	Sequence uint32
	Payload  []byte
}

func (f WireFrame) Encode() []byte {
	out := make([]byte, HeaderSize+len(f.Payload))
	out[0] = Magic0
	out[1] = Magic1
	out[2] = f.Channel
	out[3] = f.Type
	binary.BigEndian.PutUint32(out[4:8], uint32(len(f.Payload)))
	binary.BigEndian.PutUint32(out[8:12], f.Sequence)
	copy(out[HeaderSize:], f.Payload)
	return out
}

func DecodeFrame(data []byte) (WireFrame, error) {
	if len(data) < HeaderSize {
		return WireFrame{}, io.ErrUnexpectedEOF
	}
	if data[0] != Magic0 || data[1] != Magic1 {
		return WireFrame{}, fmt.Errorf("%w: 0x%02x 0x%02x", ErrInvalidMagic, data[0], data[1])
	}
	length := binary.BigEndian.Uint32(data[4:8])
	if length > MaxPayloadBytes {
		return WireFrame{}, fmt.Errorf("%w: %d", ErrPayloadTooLarge, length)
	}
	if uint32(len(data)-HeaderSize) < length {
		return WireFrame{}, io.ErrUnexpectedEOF
	}
	payload := make([]byte, length)
	copy(payload, data[HeaderSize:HeaderSize+int(length)])
	return WireFrame{
		Channel:  data[2],
		Type:     data[3],
		Sequence: binary.BigEndian.Uint32(data[8:12]),
		Payload:  payload,
	}, nil
}

func ReadFrame(r io.Reader) (WireFrame, error) {
	var hdr [HeaderSize]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return WireFrame{}, err
	}
	if hdr[0] != Magic0 || hdr[1] != Magic1 {
		return WireFrame{}, fmt.Errorf("%w: 0x%02x 0x%02x", ErrInvalidMagic, hdr[0], hdr[1])
	}
	length := binary.BigEndian.Uint32(hdr[4:8])
	if length > MaxPayloadBytes {
		return WireFrame{}, fmt.Errorf("%w: %d", ErrPayloadTooLarge, length)
	}
	var payload []byte
	if length > 0 {
		payload = make([]byte, length)
		if _, err := io.ReadFull(r, payload); err != nil {
			return WireFrame{}, err
		}
	}
	return WireFrame{
		Channel:  hdr[2],
		Type:     hdr[3],
		Sequence: binary.BigEndian.Uint32(hdr[8:12]),
		Payload:  payload,
	}, nil
}

func EncodeUDPPacket(token8 [UDPTokenLen]byte, frame WireFrame) []byte {
	raw := frame.Encode()
	out := make([]byte, UDPPrefixSize+len(raw))
	out[0] = UDPMagic0
	out[1] = UDPMagic1
	copy(out[2:UDPPrefixSize], token8[:])
	copy(out[UDPPrefixSize:], raw)
	return out
}

func DecodeUDPPacket(data []byte) ([UDPTokenLen]byte, WireFrame, error) {
	var token [UDPTokenLen]byte
	if len(data) < UDPPrefixSize+HeaderSize {
		return token, WireFrame{}, ErrInvalidUDPPkt
	}
	if data[0] != UDPMagic0 || data[1] != UDPMagic1 {
		return token, WireFrame{}, ErrInvalidUDPPkt
	}
	copy(token[:], data[2:UDPPrefixSize])
	frame, err := DecodeFrame(data[UDPPrefixSize:])
	if err != nil {
		return token, WireFrame{}, err
	}
	return token, frame, nil
}

// LanConfigMessage is sent from jyncd -> Android over ADB CH_CONTROL (0x04) so Android
// immediately upgrades control/input to Direct LAN WebSocket + UDP with zero manual IP entry.
type LanConfigMessage struct {
	Hosts   []string `json:"hosts"`
	WSPort  int      `json:"wsPort"`
	UDPPort int      `json:"udpPort"`
	Token   string   `json:"token"`
}

func NewJSONFrame(channel, opcode byte, seq uint32, v any) (WireFrame, error) {
	b, err := json.Marshal(v)
	if err != nil {
		return WireFrame{}, err
	}
	return WireFrame{
		Channel:  channel,
		Type:     opcode,
		Sequence: seq,
		Payload:  b,
	}, nil
}
