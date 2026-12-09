// The broker of examples/broker.uvs in Go, for comparison: one goroutine
// per connection, the same frames and packets, and a publish written to
// each subscriber as it arrives.
//
//	go run server.go [PORT [HOST]]
package main

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"sync"
)

type client struct {
	conn net.Conn
	mu   sync.Mutex // one write at a time
}

func (c *client) send(frame []byte) {
	c.mu.Lock()
	c.conn.Write(frame)
	c.mu.Unlock()
}

type broker struct {
	mu      sync.Mutex
	members map[string]map[*client]struct{}
}

func main() {
	port, host := 9000, "127.0.0.1"
	if len(os.Args) > 1 {
		port, _ = strconv.Atoi(os.Args[1])
	}
	if len(os.Args) > 2 {
		host = os.Args[2]
	}
	ln, err := net.Listen("tcp", net.JoinHostPort(host, strconv.Itoa(port)))
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	b := &broker{members: map[string]map[*client]struct{}{}}
	for {
		conn, err := ln.Accept()
		if err != nil {
			continue
		}
		go b.session(&client{conn: conn})
	}
}

var errInvalid = errors.New("invalid packet")

func (b *broker) session(c *client) {
	mine := map[string]struct{}{}
	defer func() {
		b.mu.Lock()
		for topic := range mine {
			b.unsubscribe(topic, c)
		}
		b.mu.Unlock()
		c.conn.Close()
	}()
	r := bufio.NewReader(c.conn)
	for {
		size, err := binary.ReadUvarint(r)
		if err != nil || size > 1<<20 {
			return
		}
		packet := make([]byte, size)
		if _, err := io.ReadFull(r, packet); err != nil {
			return
		}
		if b.handle(c, packet, mine) != nil {
			return
		}
	}
}

func (b *broker) handle(c *client, p []byte, mine map[string]struct{}) error {
	tag, p, err := uvarint(p)
	if err != nil {
		return err
	}
	switch tag {
	case 1, 3: // Subscribe, Unsubscribe
		topic, p, err := field(p)
		if err != nil || len(p) != 0 || !validTopic(topic) {
			return errInvalid
		}
		b.mu.Lock()
		if tag == 1 {
			mine[string(topic)] = struct{}{}
			group := b.members[string(topic)]
			if group == nil {
				group = map[*client]struct{}{}
				b.members[string(topic)] = group
			}
			group[c] = struct{}{}
		} else {
			delete(mine, string(topic))
			b.unsubscribe(string(topic), c)
		}
		b.mu.Unlock()
	case 2: // Publish
		topic, rest, err := field(p)
		if err != nil || !validTopic(topic) {
			return errInvalid
		}
		body, rest, err := field(rest)
		if err != nil || len(rest) != 0 {
			return errInvalid
		}
		packet := append(append(binary.AppendUvarint(nil, 1), binary.AppendUvarint(nil, uint64(len(topic)))...), topic...)
		packet = append(append(packet, binary.AppendUvarint(nil, uint64(len(body)))...), body...)
		frame := append(binary.AppendUvarint(nil, uint64(len(packet))), packet...)
		b.mu.Lock()
		group := make([]*client, 0, len(b.members[string(topic)]))
		for member := range b.members[string(topic)] {
			group = append(group, member)
		}
		b.mu.Unlock()
		for _, member := range group {
			member.send(frame)
		}
	case 4: // Ping
		if len(p) != 0 {
			return errInvalid
		}
		c.send([]byte{1, 2})
	default:
		return errInvalid
	}
	return nil
}

func (b *broker) unsubscribe(topic string, c *client) {
	if group := b.members[topic]; group != nil {
		delete(group, c)
		if len(group) == 0 {
			delete(b.members, topic)
		}
	}
}

func uvarint(p []byte) (uint64, []byte, error) {
	v, n := binary.Uvarint(p)
	if n <= 0 {
		return 0, nil, errInvalid
	}
	return v, p[n:], nil
}

func field(p []byte) ([]byte, []byte, error) {
	size, p, err := uvarint(p)
	if err != nil || uint64(len(p)) < size {
		return nil, nil, errInvalid
	}
	return p[:size], p[size:], nil
}

func validTopic(t []byte) bool {
	if len(t) == 0 {
		return false
	}
	for _, c := range t {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '.' || c == '_' || c == '-') {
			return false
		}
	}
	return true
}
