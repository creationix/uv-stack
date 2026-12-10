// Load generator for the three brokers (examples/broker.uvs, server.go,
// server.mjs). It measures the broker's resident memory from outside, so
// the same numbers mean the same thing for each.
//
//		go run loadgen.go -pid PID [-addr 127.0.0.1:9000] [-conns 10000] [-topics 100] [-rounds 50] [-churn 30s]
//
//	 1. idle:   open -conns connections; each subscribes to one of -topics topics
//	    and pings, and is counted once its pong arrives. Then wait, and
//	    measure memory per connection over the baseline.
//	 2. fanout: publish one message at a time to each topic in turn, from a
//	    connection that subscribes to nothing, and time until the last
//	    subscriber has it.
//	 3. churn:  for -churn, connect, subscribe and ping, wait for the pong, then
//	    reset the connection, -churn-parallel at a time, while the idle
//	    connections stay open. Memory is sampled each second. Waiting
//	    for the pong keeps at most -churn-parallel connections queued:
//	    without it, clients outran any broker's accepts, overflowed
//	    the kernel's listen queue and spent most of the run in one-
//	    second SYN retries, which hid the brokers' own speed.
//
// Past 20,000 connections each block of 20,000 binds its own loopback source
// address (127.0.0.2, 127.0.0.3, ...), which Linux serves without setup.
package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

var (
	addr     = flag.String("addr", "127.0.0.1:9000", "broker address")
	pid      = flag.Int("pid", 0, "broker process id, for its memory")
	conns    = flag.Int("conns", 10000, "idle subscriber connections")
	topics   = flag.Int("topics", 100, "topics the subscribers are spread over")
	rounds   = flag.Int("rounds", 50, "fanout rounds")
	churn    = flag.Duration("churn", 30*time.Second, "how long to churn connections")
	parallel = flag.Int("churn-parallel", 50, "churning connections at a time")
	label    = flag.String("label", "", "name for the result line")
	dialing  = flag.Int("connect-parallel", 256, "connections being opened at a time")
	hold     = flag.Duration("hold", 0, "keep the idle connections open this long before churning, to inspect the broker")
)

func frame(packet []byte) []byte {
	return append(binary.AppendUvarint(nil, uint64(len(packet))), packet...)
}
func str(b []byte) []byte { return append(binary.AppendUvarint(nil, uint64(len(b))), b...) }
func subscribe(topic string) []byte {
	return frame(append(binary.AppendUvarint(nil, 1), str([]byte(topic))...))
}
func publish(topic string, body []byte) []byte {
	return frame(append(append(binary.AppendUvarint(nil, 2), str([]byte(topic))...), str(body)...))
}

var ping = frame(binary.AppendUvarint(nil, 4))

// rssKB is the broker's resident memory in KiB.
func rssKB() int {
	if data, err := os.ReadFile(fmt.Sprintf("/proc/%d/status", *pid)); err == nil {
		for _, line := range strings.Split(string(data), "\n") {
			if strings.HasPrefix(line, "VmRSS:") {
				n, _ := strconv.Atoi(strings.Fields(line)[1])
				return n
			}
		}
	}
	out, err := exec.Command("ps", "-o", "rss=", "-p", strconv.Itoa(*pid)).Output()
	if err != nil {
		fmt.Fprintln(os.Stderr, "loadgen: cannot read the broker's memory:", err)
		os.Exit(1)
	}
	n, _ := strconv.Atoi(strings.TrimSpace(string(out)))
	return n
}

// cpuSeconds is the broker's user and system CPU time so far, or -1 where
// /proc is missing.
func cpuSeconds() float64 {
	data, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", *pid))
	if err != nil {
		return -1
	}
	// Fields after the command name, which is in parentheses: utime and stime are the 12th and 13th.
	fields := strings.Fields(string(data[strings.LastIndexByte(string(data), ')')+2:]))
	user, _ := strconv.Atoi(fields[11])
	system, _ := strconv.Atoi(fields[12])
	return float64(user+system) / 100 // USER_HZ
}

func dial(i int) (net.Conn, error) { return dialWithin(i, 10*time.Second) }

// dialWithin gives up on a handshake after `timeout`.
func dialWithin(i int, timeout time.Duration) (net.Conn, error) {
	d := net.Dialer{Timeout: timeout}
	if runtime.GOOS == "linux" {
		// IP_BIND_ADDRESS_NO_PORT: a socket bound to a source address takes its
		// port at connect, per destination, rather than reserving one at bind
		// across every address, which would exhaust the range for the rest.
		d.Control = func(_, _ string, c syscall.RawConn) error {
			return c.Control(func(fd uintptr) { syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, 24, 1) })
		}
	}
	if i >= 20000 {
		d.LocalAddr = &net.TCPAddr{IP: net.IPv4(127, 0, byte(i/20000/250), byte(1+i/20000%250))}
	}
	return d.Dial("tcp", *addr)
}

// A fanout round: how many subscribers have its message, and when the last did.
type round struct {
	want int64
	got  atomic.Int64
	sent time.Time
	done chan time.Duration
}

var (
	roundsMu sync.Mutex
	current  = map[uint64]*round{}
)

// readFrames reads a subscriber's frames: the pong that confirms it is
// subscribed, then messages, each counted against its round.
func readFrames(conn net.Conn, ready chan<- error) {
	r := bufio.NewReader(conn)
	first := true
	for {
		size, err := binary.ReadUvarint(r)
		if err != nil {
			if first {
				ready <- err
			}
			return
		}
		packet := make([]byte, size)
		if _, err := io.ReadFull(r, packet); err != nil {
			if first {
				ready <- err
			}
			return
		}
		if first {
			first = false
			ready <- nil
			continue
		}
		// Message: tag 1, topic, then an 8-byte body holding the round number.
		if len(packet) < 9 || packet[0] != 1 {
			continue
		}
		id := binary.BigEndian.Uint64(packet[len(packet)-8:])
		roundsMu.Lock()
		rd := current[id]
		roundsMu.Unlock()
		if rd != nil && rd.got.Add(1) == rd.want {
			rd.done <- time.Since(rd.sent)
		}
	}
}

type result struct {
	Label           string  `json:"label"`
	Conns           int     `json:"conns"`
	BaselineKB      int     `json:"baseline_kb"`
	IdleKB          int     `json:"idle_kb"`
	BytesPerConn    int     `json:"bytes_per_conn"`
	ConnectSeconds  float64 `json:"connect_seconds"`
	FanoutMedianMs  float64 `json:"fanout_median_ms"`
	FanoutMaxMs     float64 `json:"fanout_max_ms"`
	AfterFanoutKB   int     `json:"after_fanout_kb"`
	ChurnCycles     int64   `json:"churn_cycles"`
	ChurnFailed     int64   `json:"churn_failed"`
	ChurnRedialed   int64   `json:"churn_redialed"`
	ChurnMedianMs   float64 `json:"churn_median_ms"`
	ChurnP99Ms      float64 `json:"churn_p99_ms"`
	ChurnCPUSeconds float64 `json:"churn_cpu_seconds"`
	ChurnStartKB    int     `json:"churn_start_kb"`
	ChurnMaxKB      int     `json:"churn_max_kb"`
	ChurnEndKB      int     `json:"churn_end_kb"`
	SettledKB       int     `json:"settled_kb"`
}

func main() {
	flag.Parse()
	if *pid == 0 {
		fmt.Fprintln(os.Stderr, "loadgen: -pid is required")
		os.Exit(2)
	}
	res := result{Label: *label, Conns: *conns, BaselineKB: rssKB()}
	fmt.Printf("baseline   %8d KiB\n", res.BaselineKB)

	// 1. idle subscribers
	start := time.Now()
	open := make([]net.Conn, *conns)
	var wg sync.WaitGroup
	gate := make(chan struct{}, *dialing)
	var failed atomic.Int64
	for i := range open {
		wg.Add(1)
		gate <- struct{}{}
		go func(i int) {
			defer wg.Done()
			defer func() { <-gate }()
			conn, err := dial(i)
			if err != nil {
				if failed.Add(1) == 1 {
					fmt.Fprintln(os.Stderr, "loadgen: connect:", err)
				}
				return
			}
			ready := make(chan error, 1)
			go readFrames(conn, ready)
			conn.Write(append(subscribe(fmt.Sprintf("t%d", i%*topics)), ping...))
			if err := <-ready; err != nil {
				failed.Add(1)
				return
			}
			open[i] = conn
		}(i)
	}
	wg.Wait()
	if n := failed.Load(); n > 0 {
		fmt.Fprintf(os.Stderr, "loadgen: %d connections failed\n", n)
		os.Exit(1)
	}
	res.ConnectSeconds = time.Since(start).Seconds()
	time.Sleep(3 * time.Second)
	res.IdleKB = rssKB()
	res.BytesPerConn = (res.IdleKB - res.BaselineKB) * 1024 / *conns
	fmt.Printf("idle       %8d KiB  %d connections in %.1fs, %d bytes each\n", res.IdleKB, *conns, res.ConnectSeconds, res.BytesPerConn)

	// 2. fanout
	pub, err := dial(0)
	if err != nil {
		fmt.Fprintln(os.Stderr, "loadgen: publisher:", err)
		os.Exit(1)
	}
	go io.Copy(io.Discard, pub)
	var took []time.Duration
	for r := 0; r < *rounds; r++ {
		t := r % *topics
		want := int64(*conns / *topics)
		if t < *conns%*topics {
			want++
		}
		rd := &round{want: want, done: make(chan time.Duration, 1)}
		body := binary.BigEndian.AppendUint64(nil, uint64(r))
		roundsMu.Lock()
		current[uint64(r)] = rd
		roundsMu.Unlock()
		rd.sent = time.Now()
		pub.Write(publish(fmt.Sprintf("t%d", t), body))
		select {
		case d := <-rd.done:
			took = append(took, d)
		case <-time.After(30 * time.Second):
			fmt.Fprintf(os.Stderr, "loadgen: round %d: %d of %d after 30s\n", r, rd.got.Load(), want)
			os.Exit(1)
		}
	}
	sort.Slice(took, func(i, j int) bool { return took[i] < took[j] })
	ms := func(d time.Duration) float64 { return float64(d.Microseconds()) / 1000 }
	if len(took) > 0 {
		res.FanoutMedianMs, res.FanoutMaxMs = ms(took[len(took)/2]), ms(took[len(took)-1])
	}
	res.AfterFanoutKB = rssKB()
	fmt.Printf("fanout     %8d KiB  %d rounds to %d subscribers each: median %.2f ms, max %.2f ms\n",
		res.AfterFanoutKB, *rounds, *conns / *topics, res.FanoutMedianMs, res.FanoutMaxMs)

	time.Sleep(*hold)

	// 3. churn
	res.ChurnStartKB = rssKB()
	cpu0 := cpuSeconds()
	res.ChurnMaxKB = res.ChurnStartKB
	stop := time.Now().Add(*churn)
	var cycles, churnFailed, redialed atomic.Int64
	var cw sync.WaitGroup
	times := make([][]time.Duration, *parallel)
	for w := 0; w < *parallel; w++ {
		cw.Add(1)
		go func(w int) {
			defer cw.Done()
			var pong [16]byte
			for time.Now().Before(stop) {
				began := time.Now()
				// A handshake on loopback takes microseconds. One that takes
				// 100 ms lost its SYN, which the kernel would resend only
				// after a second; dial again on a fresh port instead.
				conn, err := dialWithin(0, 100*time.Millisecond)
				if err != nil {
					if ne, ok := err.(net.Error); ok && ne.Timeout() {
						redialed.Add(1)
						continue
					}
					churnFailed.Add(1)
					time.Sleep(10 * time.Millisecond)
					continue
				}
				conn.Write(append(subscribe("churn"), ping...))
				conn.SetReadDeadline(time.Now().Add(5 * time.Second))
				// The pong is the only frame a fresh connection gets: two bytes, length and tag.
				_, err = io.ReadFull(conn, pong[:len(ping)])
				conn.(*net.TCPConn).SetLinger(0)
				conn.Close()
				if err != nil {
					churnFailed.Add(1)
					continue
				}
				times[w] = append(times[w], time.Since(began))
				cycles.Add(1)
			}
		}(w)
	}
	for time.Now().Before(stop) {
		time.Sleep(time.Second)
		if kb := rssKB(); kb > res.ChurnMaxKB {
			res.ChurnMaxKB = kb
		}
	}
	cw.Wait()
	res.ChurnCycles = cycles.Load()
	res.ChurnFailed = churnFailed.Load()
	res.ChurnRedialed = redialed.Load()
	var all []time.Duration
	for _, t := range times {
		all = append(all, t...)
	}
	sort.Slice(all, func(i, j int) bool { return all[i] < all[j] })
	if len(all) > 0 {
		res.ChurnMedianMs = float64(all[len(all)/2].Microseconds()) / 1000
		res.ChurnP99Ms = float64(all[len(all)*99/100].Microseconds()) / 1000
	}
	if cpu0 >= 0 {
		res.ChurnCPUSeconds = cpuSeconds() - cpu0
	}
	res.ChurnEndKB = rssKB()
	time.Sleep(3 * time.Second)
	res.SettledKB = rssKB()
	fmt.Printf("churn      %8d KiB  %d connect-subscribe-pong-reset cycles on %.1f CPU-seconds, %d failed, %d handshakes redialed; each median %.2f ms, p99 %.2f ms; start %d, max %d, settled %d KiB\n",
		res.ChurnEndKB, res.ChurnCycles, res.ChurnCPUSeconds, res.ChurnFailed, res.ChurnRedialed, res.ChurnMedianMs, res.ChurnP99Ms, res.ChurnStartKB, res.ChurnMaxKB, res.SettledKB)

	// Reset rather than close, so no port is left in TIME_WAIT for the next run.
	for _, c := range append(open, pub) {
		c.(*net.TCPConn).SetLinger(0)
		c.Close()
	}
	line, _ := json.Marshal(res)
	fmt.Println(string(line))
}
