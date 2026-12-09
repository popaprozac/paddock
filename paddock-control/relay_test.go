package main

import (
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

// fakeHost is a linked host that answers forwarded requests the way serve does.
type fakeHost struct {
	id        string
	conn      *websocket.Conn
	mu        sync.Mutex
	requests  []string
	acquired  int
	busy      bool          // answers acquires as a Mac with no warm VM free does
	hold      chan struct{} // if set, acquires are answered once it's closed
	cancelled []string      // the tasks the control plane told it to drop, by request ID
	tag       string        // ends the names of the VMs it hands out, "abc" unless a test sets it
}

// serveFields is the line called name in testdata/serve-lines.json, which paddock's Swift tests
// decode with serve's own types, so the fake host answers with the field names serve uses.
func serveFields(t *testing.T, name string) map[string]any {
	t.Helper()
	data, err := os.ReadFile("testdata/serve-lines.json")
	if err != nil {
		t.Fatal(err)
	}
	var lines map[string]map[string]any
	if err := json.Unmarshal(data, &lines); err != nil || lines[name] == nil {
		t.Fatalf("testdata/serve-lines.json has no line %q: %v", name, err)
	}
	return lines[name]
}

func serveLine(t *testing.T, name string) string {
	t.Helper()
	line, _ := json.Marshal(serveFields(t, name))
	return string(line)
}

// startFakeHost enrolls and links a host serving image with warm warm slots, as a Mac before
// several images says so, and answers acquire, exec, screenshot and release until the test ends.
func (c *testControl) startFakeHost(t *testing.T, image string, warm int) *fakeHost {
	t.Helper()
	h := c.startFakeHostSaying(t, "mac-"+image, message{Type: "hello", Image: image})
	h.report(warm)
	return h
}

// startFakeHostSaying enrolls and links a host called name that says hello, before any slots.
func (c *testControl) startFakeHostSaying(t *testing.T, name string, hello message) *fakeHost {
	t.Helper()
	key, publicKey := newHostKey(t)
	_, enrolled := c.enroll(t, c.token(t), name, publicKey)
	conn, _, err := c.link(t, enrolled.Host, key)
	if err != nil {
		t.Fatal(err)
	}
	conn.SetReadLimit(1 << 20) // serve's, in ControlClient.swift
	h := &fakeHost{id: enrolled.Host, conn: conn, tag: "abc"}
	t.Cleanup(func() { conn.CloseNow() })
	busyLine, refusedLine, acquired := serveLine(t, "busy"), serveLine(t, "refused"), serveFields(t, "acquired")
	ctx := context.Background()
	wsjson.Write(ctx, conn, hello)
	go func() {
		for {
			var m message
			if err := wsjson.Read(ctx, conn, &m); err != nil {
				return
			}
			if m.Type != "request" {
				continue
			}
			h.mu.Lock()
			h.requests = append(h.requests, m.Serve)
			h.mu.Unlock()
			var request map[string]any
			json.Unmarshal([]byte(m.Serve), &request)
			reply := func(line string, done bool) {
				wsjson.Write(ctx, conn, message{Type: "response", ID: m.ID, Line: line, Done: done})
			}
			switch request["op"] {
			case "acquire":
				image, _ := request["image"].(string)
				if image == "" {
					image = hello.Image
				}
				h.mu.Lock()
				busy, hold := h.busy, h.hold
				h.acquired++
				vm := image + "-slot1-" + h.tag
				if h.acquired > 1 {
					vm += strconv.Itoa(h.acquired)
				}
				h.mu.Unlock()
				if busy {
					reply(busyLine, true)
					continue
				}
				go func() {
					if hold != nil {
						<-hold
					}
					fields := maps.Clone(acquired)
					fields["vm"] = vm
					line, _ := json.Marshal(fields)
					reply(string(line), true)
				}()
			case "exec":
				reply(`{"output":"hello"}`, false)
				reply(`{"exit":0}`, true)
			case "screenshot":
				wsjson.Write(ctx, conn, message{Type: "response", ID: m.ID, Data: []byte("PNG1")})
				wsjson.Write(ctx, conn, message{Type: "response", ID: m.ID, Data: []byte("PNG2")})
				reply(`{}`, true)
			case "release":
				reply(`{"vm":"`+request["vm"].(string)+`"}`, true)
			case "get":
				wsjson.Write(ctx, conn, message{Type: "response", ID: m.ID, Data: []byte("LOG")})
				reply(`{}`, true)
			case "task", "put":
				// The bundle or file arrives as uploads after the request; a task's result goes
				// back as data.
				var bundle []byte
				cancelled := false
				for {
					var piece message
					if err := wsjson.Read(ctx, conn, &piece); err != nil {
						return
					}
					if piece.Type == "cancel" && piece.ID == m.ID {
						h.mu.Lock()
						h.cancelled = append(h.cancelled, m.ID)
						h.mu.Unlock()
						cancelled = true
						break
					}
					if piece.Type != "upload" || piece.ID != m.ID {
						continue
					}
					bundle = append(bundle, piece.Data...)
					if piece.Done {
						break
					}
				}
				if cancelled {
					continue
				}
				reply(`{"output":"got `+string(bundle)+`"}`, false)
				wsjson.Write(ctx, conn, message{Type: "response", ID: m.ID, Data: []byte("NEW-COMMITS")})
				reply(`{"exit":0}`, true)
			case "view":
				// A view's input arrives as uploads while it answers: each one answered at once, the
				// last ending it; a cancel ends it too.
				for {
					var piece message
					if err := wsjson.Read(ctx, conn, &piece); err != nil {
						return
					}
					if piece.Type == "cancel" && piece.ID == m.ID {
						h.mu.Lock()
						h.cancelled = append(h.cancelled, m.ID)
						h.mu.Unlock()
						break
					}
					if piece.Type != "upload" || piece.ID != m.ID {
						continue
					}
					reply(`{"got":"`+string(piece.Data)+`"}`, false)
					if piece.Done {
						reply(`{"ended":true}`, true)
						break
					}
				}
			default:
				reply(refusedLine, true)
			}
		}
	}()
	return h
}

func (h *fakeHost) report(warm int) {
	var slots []slot
	for i := 0; i < warm; i++ {
		slots = append(slots, slot{Number: i + 1, State: "warm"})
	}
	if len(slots) == 0 {
		slots = []slot{{Number: 1, State: "assigned"}}
	}
	h.reportSlots(slots)
}

func (h *fakeHost) reportSlots(slots []slot) {
	wsjson.Write(context.Background(), h.conn, message{Type: "capacity", Slots: slots})
}

func (h *fakeHost) all() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]string(nil), h.requests...)
}

func (h *fakeHost) sawRequest(op string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, line := range h.requests {
		if strings.Contains(line, `"op":"`+op+`"`) {
			return true
		}
	}
	return false
}

// newClient enrolls a client and opens its link.
func (c *testControl) newClient(t *testing.T) (string, *websocket.Conn) {
	t.Helper()
	key, publicKey := newHostKey(t)
	_, client := c.enrollAs(t, clientKind, c.loginToken(t), publicKey)
	conn, _, err := c.clientLinkAs(t, client.Client, key, clientContext)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.CloseNow() })
	return client.Client, conn
}

// ask sends a request on a client link and returns its answers up to the one marked done.
func ask(t *testing.T, conn *websocket.Conn, request message) []message {
	t.Helper()
	request.Type = "request"
	data, _ := marshal(request) // as paddock's Swift client encodes it: no HTML escaping
	return askEncoded(t, conn, request.ID, data)
}

func askEncoded(t *testing.T, conn *websocket.Conn, id string, request []byte) []message {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := conn.Write(ctx, websocket.MessageText, request); err != nil {
		t.Fatal(err)
	}
	var answers []message
	for {
		var m message
		if err := wsjson.Read(ctx, conn, &m); err != nil {
			t.Fatalf("waiting for %s: %v; so far %+v", id, err, answers)
		}
		if m.ID != id {
			continue
		}
		answers = append(answers, m)
		if m.Done {
			return answers
		}
	}
}

func (c *testControl) waitUntilOnline(t *testing.T, image string) {
	c.waitFor(t, image+" online", func(list []hostStatus) bool {
		for _, h := range list {
			if h.Online && h.Image == image && len(h.Slots) > 0 {
				return true
			}
		}
		return false
	})
}

func TestAcquireGoesToAWarmHostAndTheVMIsTheClientsAlone(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	alice, aliceConn := c.newClient(t)
	_, bobConn := c.newClient(t)

	got := ask(t, aliceConn, message{ID: "1", Op: "acquire", Serve: serveLine(t, "acquire")})
	last := got[len(got)-1]
	if last.Error != "" || !strings.Contains(last.Line, `"vm":"golden-slot1-abc"`) || !strings.Contains(last.Line, `"host":"mac-golden"`) {
		t.Fatalf("acquire answers %+v", got)
	}
	var forwarded struct {
		Op    string   `json:"op"`
		Allow []string `json:"allow"`
		Idle  float64  `json:"idle"`
	}
	if json.Unmarshal([]byte(host.all()[0]), &forwarded); forwarded.Op != "acquire" ||
		strings.Join(forwarded.Allow, " ") != "github.com *.example.org" || forwarded.Idle != 5400 {
		t.Fatalf("the host got %v", host.all())
	}
	if h := c.srv.state.handout("golden-slot1-abc"); h == nil || h.Client != alice || h.Host != host.id {
		t.Fatalf("hand-out %+v", h)
	}

	exec := `{"op":"exec","vm":"golden-slot1-abc","command":"uname"}`
	if got := ask(t, bobConn, message{ID: "2", Op: "exec", Serve: exec}); !strings.Contains(got[0].Error, "isn't a VM you acquired") {
		t.Fatalf("another client's exec: %+v", got)
	}
	got = ask(t, aliceConn, message{ID: "3", Op: "exec", Serve: exec})
	if len(got) != 2 || got[0].Line != `{"output":"hello"}` || got[1].Line != `{"exit":0}` {
		t.Fatalf("exec answers %+v", got)
	}

	got = ask(t, aliceConn, message{ID: "4", Op: "screenshot", Serve: `{"op":"screenshot","vm":"golden-slot1-abc","result":"/etc/hosts"}`})
	if len(got) != 3 || string(got[0].Data)+string(got[1].Data) != "PNG1PNG2" {
		t.Fatalf("screenshot answers %+v", got)
	}
	for _, line := range host.all() {
		if strings.Contains(line, "/etc/hosts") {
			t.Fatalf("a client's host path reached the host: %s", line)
		}
	}

	ask(t, aliceConn, message{ID: "5", Op: "release", Serve: `{"op":"release","vm":"golden-slot1-abc"}`})
	if c.srv.state.handout("golden-slot1-abc") != nil {
		t.Fatal("still handed out after release")
	}
}

func TestAcquireWaitsForAWarmSlotThenGetsIt(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 0)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ctx, cancel := contextWithTimeout()
	defer cancel()
	wsjson.Write(ctx, conn, message{Type: "request", ID: "1", Op: "acquire"})
	var note message
	if err := wsjson.Read(ctx, conn, &note); err != nil || !strings.Contains(note.Note, "waiting") || note.Done {
		t.Fatalf("expected a waiting note, got %+v, %v", note, err)
	}
	host.report(1)
	var answer message
	if err := wsjson.Read(ctx, conn, &answer); err != nil || !strings.Contains(answer.Line, "golden-slot1-abc") || !answer.Done {
		t.Fatalf("after a slot went warm: %+v, %v", answer, err)
	}
}

// eventually fails the test unless check comes true within 5 s.
func eventually(t *testing.T, what string, check func() bool) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); !check(); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
	}
}

// A host reports its slots up to a second late, so a slot just handed out isn't offered again
// before the host says what's in it.
func TestASlotJustHandedOutIsntOfferedAgain(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	ctx, cancel := contextWithTimeout()
	defer cancel()
	wsjson.Write(ctx, conn, message{Type: "request", ID: "2", Op: "acquire"})
	var note message
	if err := wsjson.Read(ctx, conn, &note); err != nil || !strings.Contains(note.Note, "waiting") {
		t.Fatalf("the second acquire: %+v, %v; the host got %v", note, err, host.all())
	}
	host.report(1)
	var answer message
	if err := wsjson.Read(ctx, conn, &answer); err != nil || !strings.Contains(answer.Line, "golden-slot1-abc2") {
		t.Fatalf("after the host reported a warm slot: %+v, %v", answer, err)
	}
}

// A Mac with no warm VM free after all, as when a person there took it, answers busy; the acquire
// goes back to the front of the queue and another Mac's warm VM serves it.
func TestABusyMacSendsTheAcquireToAnother(t *testing.T) {
	c := newTestControl(t)
	busy := c.startFakeHost(t, "golden", 2)
	busy.mu.Lock()
	busy.busy = true
	busy.mu.Unlock()
	free := c.startFakeHost(t, "golden", 1)
	c.waitFor(t, "both hosts warm", func(list []hostStatus) bool {
		warm := 0
		for _, h := range list {
			if h.Online && len(h.Slots) > 0 {
				warm++
			}
		}
		return warm == 2
	})
	_, conn := c.newClient(t)
	got := ask(t, conn, message{ID: "1", Op: "acquire"})
	if last := got[len(got)-1]; last.Error != "" || !strings.Contains(last.Line, "golden-slot1-abc") {
		t.Fatalf("acquire answers %+v", got)
	}
	if !busy.sawRequest("acquire") {
		t.Fatal("the Mac with the most warm slots wasn't asked first")
	}
	if h := c.srv.state.handout("golden-slot1-abc"); h == nil || h.Host != free.id {
		t.Fatalf("hand-out %+v, want it on %s", h, free.id)
	}
}

// A VM that reaches the control plane after its client left goes back to its Mac, rather than
// staying handed out to someone who never learned its name.
func TestAVMWhoseClientLeftIsReleased(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	hold := make(chan struct{})
	host.mu.Lock()
	host.hold = hold
	host.mu.Unlock()
	c.waitUntilOnline(t, "golden")
	client, conn := c.newClient(t)
	ctx, cancel := contextWithTimeout()
	defer cancel()
	wsjson.Write(ctx, conn, message{Type: "request", ID: "1", Op: "acquire"})
	eventually(t, "the host to get the acquire", func() bool { return host.sawRequest("acquire") })
	conn.Close(websocket.StatusNormalClosure, "")
	eventually(t, "the client's link to close", func() bool {
		c.srv.mu.Lock()
		defer c.srv.mu.Unlock()
		return len(c.srv.clientLinks[client]) == 0
	})
	close(hold)
	eventually(t, "the VM to go back", func() bool {
		return host.sawRequest("release") && c.srv.state.handout("golden-slot1-abc") == nil
	})
}

func TestAcquireNamesTheImagesThePoolServes(t *testing.T) {
	c := newTestControl(t)
	c.startFakeHost(t, "golden", 1)
	c.startFakeHost(t, "ci", 1)
	c.waitUntilOnline(t, "golden")
	c.waitUntilOnline(t, "ci")
	_, conn := c.newClient(t)
	if got := ask(t, conn, message{ID: "1", Op: "acquire", Image: "xcode"}); !strings.Contains(got[0].Error, "ci, golden") {
		t.Fatalf("an image nobody serves: %+v", got)
	}
	if got := ask(t, conn, message{ID: "2", Op: "acquire"}); !strings.Contains(got[0].Error, "--image") {
		t.Fatalf("no image with two in the pool: %+v", got)
	}
	if got := ask(t, conn, message{ID: "3", Op: "acquire", Image: "ci"}); !strings.Contains(got[len(got)-1].Line, "ci-slot1-abc") {
		t.Fatalf("acquire --image ci: %+v", got)
	}
}

func TestRemovingAClientReleasesItsVMs(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	client, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	c.srv.admin(adminRequest{Op: "remove-client", Host: client}, nil)
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) && (c.srv.state.handout("golden-slot1-abc") != nil || !host.sawRequest("release")) {
		time.Sleep(10 * time.Millisecond)
	}
	if c.srv.state.handout("golden-slot1-abc") != nil || !host.sawRequest("release") {
		t.Fatalf("the removed client's VM wasn't released: %v", host.all())
	}
}

// A Mac whose serve stopped or restarted no longer has the VMs it handed out, so a report that
// names a hand-out's VM in no slot forgets it. One that still names it, even as warm, as a report
// sent just before the hand-out does, keeps it.
func TestAHandOutIsForgottenWhenItsMacNoLongerReportsTheVM(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 2)
	c.waitUntilOnline(t, "golden")
	client, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	ask(t, conn, message{ID: "2", Op: "acquire"})
	ctx := context.Background()
	wsjson.Write(ctx, host.conn, message{Type: "capacity", Slots: []slot{
		{Number: 1, State: "warm", VM: "golden-slot1-abc"}, {Number: 2, State: "assigned", VM: "golden-slot1-abc2"}}})
	wsjson.Write(ctx, host.conn, message{Type: "capacity", Slots: []slot{
		{Number: 1, State: "assigned", VM: "golden-slot1-abc"}, {Number: 2, State: "warm", VM: "golden-slot2-new"}}})
	released := `"event":"released","host":"` + host.id + `","client":"` + client +
		`","vm":"golden-slot1-abc2","reason":"the Mac no longer has it"`
	eventually(t, "the VM the Mac no longer has to be released", func() bool {
		audited, _ := os.ReadFile(filepath.Join(c.dir, "audit.log"))
		return strings.Contains(string(audited), released)
	})
	if c.srv.state.handout("golden-slot1-abc2") != nil {
		t.Fatal("the VM the Mac no longer has is still handed out")
	}
	if c.srv.state.handout("golden-slot1-abc") == nil {
		t.Fatal("a VM the Mac still reports was forgotten")
	}
	// A release that lost the race to that report records nothing more.
	c.srv.releaseOn(client, host.id, "golden-slot1-abc2", "client removed")
	audited, _ := os.ReadFile(filepath.Join(c.dir, "audit.log"))
	if n := strings.Count(string(audited), `"event":"released"`); n != 1 {
		t.Fatalf("%d released events for one hand-out:\n%s", n, audited)
	}
}

// Of the paths racing to end a hand-out, only the one that removes it gets told so.
func TestAHandOutIsRemovedOnce(t *testing.T) {
	st, err := openState(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := st.addHandout(handout{VM: "golden-slot1-abc", Host: "host", Client: "client"}); err != nil {
		t.Fatal(err)
	}
	first, err1 := st.removeHandout("golden-slot1-abc")
	second, err2 := st.removeHandout("golden-slot1-abc")
	if !first || second || err1 != nil || err2 != nil {
		t.Fatalf("removals: %v (%v), then %v (%v); want true, then false", first, err1, second, err2)
	}
}

func TestATasksBundleGoesUpAndItsResultComesBack(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	ctx, cancel := contextWithTimeout()
	defer cancel()
	task := `{"op":"task","vm":"golden-slot1-abc","command":"make","bundle":"/etc/hosts","result":"/etc/passwd"}`
	wsjson.Write(ctx, conn, message{Type: "request", ID: "2", Op: "task", Serve: task})
	wsjson.Write(ctx, conn, message{Type: "upload", ID: "2", Data: []byte("BUN")})
	wsjson.Write(ctx, conn, message{Type: "upload", ID: "2", Data: []byte("DLE"), Done: true})
	var answers []message
	for {
		var m message
		if err := wsjson.Read(ctx, conn, &m); err != nil {
			t.Fatalf("task answers: %v; so far %+v", err, answers)
		}
		answers = append(answers, m)
		if m.Done {
			break
		}
	}
	if len(answers) != 3 || answers[0].Line != `{"output":"got BUNDLE"}` || string(answers[1].Data) != "NEW-COMMITS" {
		t.Fatalf("task answers %+v", answers)
	}
	for _, line := range host.all() {
		if strings.Contains(line, "/etc/") {
			t.Fatalf("a client's path reached the host: %s", line)
		}
	}
}

func TestARequestMustCarryTheOperationItsRoutedAs(t *testing.T) {
	c := newTestControl(t)
	c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	got := ask(t, conn, message{ID: "2", Op: "exec", Serve: `{"op":"task","vm":"golden-slot1-abc","command":"make"}`})
	if !strings.Contains(got[0].Error, "carries 'task'") {
		t.Fatalf("a task sent as exec: %+v", got)
	}
}

// What a host uses reaches logged-in clients, with who holds each VM and which are theirs, and
// moves nothing in the queue: a usage report doesn't clear a busy mark the way a capacity report
// does.
func TestUsageReachesClientsWithWhoHoldsEachVM(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 0)
	ctx, cancel := contextWithTimeout()
	defer cancel()
	// The host's word on who holds a VM, as slot 2 claims, doesn't reach clients.
	wsjson.Write(ctx, host.conn, message{Type: "capacity", Slots: []slot{
		{Number: 1, State: "warm", VM: "golden-slot1-abc"}, {Number: 2, State: "warm", VM: "golden-slot2-xyz", Holder: "mallory", Yours: true}}})
	c.waitUntilOnline(t, "golden")
	eventually(t, "two warm slots", func() bool {
		list := c.srv.status("")
		return len(list) == 1 && len(list[0].Slots) == 2 && list[0].Slots[1].State == "warm"
	})
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	c.srv.markHost(host.id, func(l *link) { l.busy = true })
	cpu, vmCPU, disk := 23.5, 112.0, uint64(500<<30)
	wsjson.Write(ctx, host.conn, message{Type: "usage",
		Usage: &macUsage{CPU: &cpu, MemoryUsed: 20 << 30, MemoryTotal: 36 << 30, Pressure: "warn", Thermal: "fair", DiskFree: &disk},
		Slots: []slot{
			{Number: 1, State: "assigned", VM: "golden-slot1-abc", Age: 12, Usage: &vmUsage{CPU: &vmCPU, Memory: 13 << 30}},
			{Number: 2, State: "warm", VM: "golden-slot2-xyz", Age: 40, Usage: &vmUsage{Memory: 9 << 30}},
		}})
	eventually(t, "the usage report", func() bool { return c.srv.status("")[0].Usage != nil })

	got := ask(t, conn, message{ID: "2", Op: "hosts"})
	reply := got[len(got)-1]
	if len(reply.Hosts) != 1 || reply.Waiting == nil || *reply.Waiting != 0 {
		t.Fatalf("hosts reply %+v", reply)
	}
	h := reply.Hosts[0]
	if h.Usage == nil || *h.Usage.CPU != 23.5 || h.Usage.Pressure != "warn" || h.Usage.Thermal != "fair" {
		t.Fatalf("host usage %+v", h.Usage)
	}
	held, warm := h.Slots[0], h.Slots[1]
	if held.State != "assigned" || held.Holder != "zach on studio" || !held.Yours || held.Age != 12 || held.Usage == nil || *held.Usage.CPU != 112 {
		t.Fatalf("the held slot %+v", held)
	}
	if warm.Holder != "" || warm.Yours || warm.Age != 40 || warm.Usage == nil || warm.Usage.CPU != nil || warm.Usage.Memory != 9<<30 {
		t.Fatalf("the warm slot %+v", warm)
	}
	// Another client of the same name sees who holds it, but not as its own.
	_, other := c.newClient(t)
	got = ask(t, other, message{ID: "3", Op: "hosts"})
	if held := got[len(got)-1].Hosts[0].Slots[0]; held.Holder != "zach on studio" || held.Yours {
		t.Fatalf("the held slot, to another client %+v", held)
	}
	c.srv.mu.Lock()
	l := c.srv.links[host.id]
	c.srv.mu.Unlock()
	l.mu.Lock()
	busy := l.busy
	l.mu.Unlock()
	if !busy {
		t.Fatal("a usage report cleared the host's busy mark")
	}
}

// A client that leaves partway through a task's upload leaves the Mac holding part of a bundle:
// the control plane tells the Mac to drop it rather than wait for the rest.
func TestATaskWhoseClientLeavesMidUploadIsCancelledOnTheMac(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	ctx, cancel := contextWithTimeout()
	defer cancel()
	wsjson.Write(ctx, conn, message{Type: "request", ID: "2", Op: "task", Serve: `{"op":"task","vm":"golden-slot1-abc","command":"true"}`})
	wsjson.Write(ctx, conn, message{Type: "upload", ID: "2", Data: []byte("PART")})
	eventually(t, "the host to get the task", func() bool { return host.sawRequest("task") })
	conn.Close(websocket.StatusNormalClosure, "")
	eventually(t, "the host to be told to drop the upload", func() bool {
		host.mu.Lock()
		defer host.mu.Unlock()
		return len(host.cancelled) == 1
	})
}

// readAnswer reads the client link until the next answer to id.
func readAnswer(t *testing.T, ctx context.Context, conn *websocket.Conn, id string) message {
	t.Helper()
	for {
		var m message
		if err := wsjson.Read(ctx, conn, &m); err != nil {
			t.Fatalf("waiting for an answer to %s: %v", id, err)
		}
		if m.ID == id {
			return m
		}
	}
}

// A view's input reaches the Mac while it runs, and the Mac's answers come back before the input
// is over: each upload is answered before the next is sent.
func TestAViewCarriesInputUpAndAnswersBackWhileItRuns(t *testing.T) {
	c := newTestControl(t)
	c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	ctx, cancel := contextWithTimeout()
	defer cancel()
	wsjson.Write(ctx, conn, message{Type: "request", ID: "2", Op: "view", Serve: `{"op":"view","vm":"golden-slot1-abc"}`})
	wsjson.Write(ctx, conn, message{Type: "upload", ID: "2", Data: []byte("A")})
	if got := readAnswer(t, ctx, conn, "2"); got.Line != `{"got":"A"}` || got.Done {
		t.Fatalf("first answer %+v", got)
	}
	wsjson.Write(ctx, conn, message{Type: "upload", ID: "2", Data: []byte("B"), Done: true})
	if got := readAnswer(t, ctx, conn, "2"); got.Line != `{"got":"B"}` || got.Done {
		t.Fatalf("second answer %+v", got)
	}
	if got := readAnswer(t, ctx, conn, "2"); got.Line != `{"ended":true}` || !got.Done {
		t.Fatalf("last answer %+v", got)
	}
}

// A client that leaves while its view runs has the view stopped on the Mac.
func TestAViewWhoseClientLeavesIsCancelledOnTheMac(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	ctx, cancel := contextWithTimeout()
	defer cancel()
	wsjson.Write(ctx, conn, message{Type: "request", ID: "2", Op: "view", Serve: `{"op":"view","vm":"golden-slot1-abc"}`})
	wsjson.Write(ctx, conn, message{Type: "upload", ID: "2", Data: []byte("A")})
	readAnswer(t, ctx, conn, "2")
	conn.Close(websocket.StatusNormalClosure, "")
	eventually(t, "the host to be told to stop the view", func() bool {
		host.mu.Lock()
		defer host.mu.Unlock()
		return len(host.cancelled) == 1
	})
}

// Only the client holding a VM can view it.
func TestAViewOfSomeoneElsesVMIsRefused(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, owner := c.newClient(t)
	ask(t, owner, message{ID: "1", Op: "acquire"})
	_, other := c.newClient(t)
	got := ask(t, other, message{ID: "1", Op: "view", Serve: `{"op":"view","vm":"golden-slot1-abc"}`})
	if !strings.Contains(got[0].Error, "isn't a VM you acquired") || host.sawRequest("view") {
		t.Fatalf("another client's view %+v", got)
	}
}

// A release the Mac never got, as one sent while it was offline, is kept and sent again once the
// Mac reports the VM.
func TestAReleaseTheMacDidntGetIsSentAgainWhenItReports(t *testing.T) {
	c := newTestControl(t)
	key, publicKey := newHostKey(t)
	_, enrolled := c.enroll(t, c.token(t), "studio", publicKey)
	vm := "golden-slot1-abc"
	if err := c.srv.state.addHandout(handout{VM: vm, Host: enrolled.Host, Client: "client-gone", Since: time.Now()}); err != nil {
		t.Fatal(err)
	}
	c.srv.releaseAll("client-gone")
	if h := c.srv.state.handout(vm); h == nil || h.Releasing != "client removed" {
		t.Fatalf("after a release to an offline Mac: %+v", h)
	}

	conn, _, err := c.link(t, enrolled.Host, key)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.CloseNow() })
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	wsjson.Write(ctx, conn, message{Type: "capacity", Slots: []slot{{Number: 1, State: "assigned", VM: vm}}})
	var request message
	if err := wsjson.Read(ctx, conn, &request); err != nil || request.Serve != `{"op":"release","vm":"`+vm+`"}` {
		t.Fatalf("request %+v, %v", request, err)
	}
	if c.srv.state.handout(vm) == nil {
		t.Fatal("the hand-out was forgotten before the Mac answered")
	}
	wsjson.Write(ctx, conn, message{Type: "response", ID: request.ID, Line: `{"vm":"` + vm + `"}`, Done: true})
	eventually(t, "the hand-out to be forgotten", func() bool { return c.srv.state.handout(vm) == nil })
	audited, _ := os.ReadFile(filepath.Join(c.dir, "audit.log"))
	if !strings.Contains(string(audited), `"event":"released","host":"`+enrolled.Host+`","client":"client-gone","vm":"`+vm+`","reason":"client removed"`) {
		t.Fatalf("audit log:\n%s", audited)
	}
}

// A command full of '<' reaches the Mac: HTML-escaped, it grew past what serve reads in one
// message, and the Mac's link closed with every request on it.
func TestACommandFullOfAngleBracketsReachesTheMac(t *testing.T) {
	c := newTestControl(t)
	c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	exec, _ := marshal(map[string]string{"op": "exec", "vm": "golden-slot1-abc", "command": strings.Repeat("<", 200_000)})
	if got := ask(t, conn, message{ID: "2", Op: "exec", Serve: string(exec)}); got[len(got)-1].Line != `{"exit":0}` {
		t.Fatalf("exec answers %+v", got)
	}
}

// A request over what serve reads in one message is refused as that request's error; the Mac's
// link stays open for the rest.
func TestARequestTooBigForTheMacIsRefusedAndTheMacStaysOnline(t *testing.T) {
	c := newTestControl(t)
	c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	// U+2028 is three bytes as it comes, sent as is, and six once escaped on its way to the Mac,
	// as JSON encoders do: 900 KB from the client is 2 MB for the Mac.
	exec := `{"op":"exec","vm":"golden-slot1-abc","command":"` + strings.Repeat("\u2028", 300_000) + `"}`
	request := `{"type":"request","id":"2","op":"exec","serve":"` + strings.ReplaceAll(exec, `"`, `\"`) + `"}`
	if got := askEncoded(t, conn, "2", []byte(request)); !strings.Contains(got[len(got)-1].Error, "too big: it's over 1 MiB") {
		t.Fatalf("too big an exec: %+v", got[len(got)-1].Error)
	}
	small := `{"op":"exec","vm":"golden-slot1-abc","command":"uname"}`
	if got := ask(t, conn, message{ID: "3", Op: "exec", Serve: small}); got[len(got)-1].Line != `{"exit":0}` {
		t.Fatalf("the next exec: %+v", got)
	}
}

// A removed Mac's VMs are no longer anyone's: their clients would otherwise be told forever that
// the Mac isn't online.
func TestRemovingAMacForgetsItsHandOuts(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	if c.srv.state.handout("golden-slot1-abc") == nil {
		t.Fatal("not handed out")
	}
	if response := c.srv.admin(adminRequest{Op: "remove-host", Host: host.id}, nil); response.Removed != host.id {
		t.Fatalf("remove: %+v", response)
	}
	if h := c.srv.state.handout("golden-slot1-abc"); h != nil {
		t.Fatalf("still handed out: %+v", h)
	}
	log, _ := os.ReadFile(filepath.Join(c.dir, "audit.log"))
	if !strings.Contains(string(log), "its Mac was removed") {
		t.Fatalf("no release in the audit log:\n%s", log)
	}
}

// A Mac that hands out a VM someone already holds, which serve never does, is refused: taking its
// word would give the other client's VM to this one.
func TestAVMHandedOutAlreadyIsntHandedOutAgain(t *testing.T) {
	c := newTestControl(t)
	first := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	alice, aliceConn := c.newClient(t)
	ask(t, aliceConn, message{ID: "1", Op: "acquire"})
	if h := c.srv.state.handout("golden-slot1-abc"); h == nil || h.Host != first.id {
		t.Fatalf("hand-out %+v", h)
	}
	c.startFakeHost(t, "golden", 1) // names its first VM as the other did
	c.waitFor(t, "a second Mac", func(list []hostStatus) bool { return len(list) == 2 && list[0].Online && list[1].Online })
	_, bobConn := c.newClient(t)
	got := ask(t, bobConn, message{ID: "2", Op: "acquire"})
	if !strings.Contains(got[len(got)-1].Error, "'golden-slot1-abc', which is handed out already") {
		t.Fatalf("acquire answers %+v", got)
	}
	if h := c.srv.state.handout("golden-slot1-abc"); h == nil || h.Client != alice || h.Host != first.id {
		t.Fatalf("the hand-out changed: %+v", h)
	}
}

// The Mac's report may say the VM is handed out before its acquire's answer comes back; its other
// warm slot stays free.
func TestAHandOutTheMacReportedAlreadyLeavesTheOtherSlotsWarm(t *testing.T) {
	l := &link{slots: []slot{{Number: 1, VM: "x", State: "assigned"}, {Number: 2, VM: "y", State: "warm"}}}
	l.markAssigned("x", "")
	if l.slots[1].State != "warm" {
		t.Fatalf("slots %+v", l.slots)
	}
	l.markAssigned("y", "")
	if l.slots[1].State != "assigned" {
		t.Fatalf("slots %+v", l.slots)
	}
}

// A VM the host's last report doesn't name marks a warm slot of its own image handed out, not
// another image's.
func TestAHandOutTheReportDoesntNameMarksASlotOfItsImage(t *testing.T) {
	l := &link{slots: []slot{{Number: 1, State: "warm", Image: "pa"}, {Number: 2, State: "warm", Image: "pb"}}}
	l.markAssigned("pb-new", "pb")
	if l.slots[0].State != "warm" || l.slots[1].State != "assigned" {
		t.Fatalf("slots %+v", l.slots)
	}
}

// A put's file goes up as a task's bundle does, and a get's comes back as a screenshot does; the
// client's paths on its own Mac never reach the host.
func TestAPutsFileGoesUpAndAGetsComesBack(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	ctx, cancel := contextWithTimeout()
	defer cancel()
	put := `{"op":"put","vm":"golden-slot1-abc","file":"/Users/someone/.ssh/id_ed25519","path":"work/a.txt","name":"a.txt"}`
	wsjson.Write(ctx, conn, message{Type: "request", ID: "2", Op: "put", Serve: put})
	wsjson.Write(ctx, conn, message{Type: "upload", ID: "2", Data: []byte("FI")})
	wsjson.Write(ctx, conn, message{Type: "upload", ID: "2", Data: []byte("LE"), Done: true})
	var answers []message
	for {
		var m message
		if err := wsjson.Read(ctx, conn, &m); err != nil {
			t.Fatalf("put answers: %v; so far %+v", err, answers)
		}
		answers = append(answers, m)
		if m.Done {
			break
		}
	}
	if answers[0].Line != `{"output":"got FILE"}` || answers[len(answers)-1].Line != `{"exit":0}` {
		t.Fatalf("put answers %+v", answers)
	}
	get := `{"op":"get","vm":"golden-slot1-abc","path":"log.txt","result":"/Users/someone/.zshrc"}`
	if got := ask(t, conn, message{ID: "3", Op: "get", Serve: get}); len(got) != 2 || string(got[0].Data) != "LOG" {
		t.Fatalf("get answers %+v", got)
	}
	for _, line := range host.all() {
		if strings.Contains(line, "/Users/someone") || strings.Contains(line, `"file"`) {
			t.Fatalf("a client's path reached the host: %s", line)
		}
	}
}

func TestAnAcquireCarriesItsIdleTimeUpToThePoolsMost(t *testing.T) {
	forwardedIdle := func(host *fakeHost) []float64 {
		var idle []float64
		for _, line := range host.all() {
			var request struct {
				Op   string  `json:"op"`
				Idle float64 `json:"idle"`
			}
			if json.Unmarshal([]byte(line), &request); request.Op == "acquire" {
				idle = append(idle, request.Idle)
			}
		}
		return idle
	}
	c := newTestControl(t)
	c.srv.maxIdle = 2 * time.Hour
	host := c.startFakeHost(t, "golden", 2)
	c.waitUntilOnline(t, "golden")
	_, conn := c.newClient(t)
	for i, asked := range []string{`"idle":10800`, `"idle":0`, `"idle":"4h"`, `"idle":90.5`} {
		got := ask(t, conn, message{ID: fmt.Sprint("refused", i), Op: "acquire", Serve: `{"op":"acquire",` + asked + `}`})
		if last := got[len(got)-1]; last.Error == "" {
			t.Fatalf("an acquire with %s: %+v", asked, got)
		}
	}
	if got := ask(t, conn, message{ID: "1", Op: "acquire", Serve: `{"op":"acquire","idle":10800}`}); !strings.Contains(got[0].Error, "at most 2h") {
		t.Fatalf("an acquire over the pool's most says %+v", got)
	}
	ask(t, conn, message{ID: "2", Op: "acquire", Serve: `{"op":"acquire","idle":5400}`})
	ask(t, conn, message{ID: "3", Op: "acquire"})
	if idle := forwardedIdle(host); fmt.Sprint(idle) != "[5400 3600]" {
		t.Fatalf("the Mac was asked for idle times %v; want the one asked for, then serve's default", idle)
	}

	// A pool whose most is under serve's default sends its most instead.
	c = newTestControl(t)
	c.srv.maxIdle = 30 * time.Minute
	host = c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	_, conn = c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	if idle := forwardedIdle(host); fmt.Sprint(idle) != "[1800]" {
		t.Fatalf("the Mac was asked for idle times %v; want the pool's most", idle)
	}
}

func TestAVMItsMacWipedForGoingUnusedSaysSoToItsHolder(t *testing.T) {
	c := newTestControl(t)
	host := c.startFakeHost(t, "golden", 1)
	c.waitUntilOnline(t, "golden")
	client, conn := c.newClient(t)
	_, otherConn := c.newClient(t)
	ask(t, conn, message{ID: "1", Op: "acquire"})
	ask(t, conn, message{ID: "2", Op: "renew", Serve: `{"op":"renew","vm":"golden-slot1-abc"}`})
	if !host.sawRequest("renew") {
		t.Fatal("renew didn't reach the Mac")
	}

	// Another Mac can't make the pool forget this one's hand-outs.
	other := c.startFakeHost(t, "other", 1)
	why := "'golden-slot1-abc' lapsed after 1h unused, and was wiped"
	ctx := context.Background()
	wsjson.Write(ctx, other.conn, message{Type: "lapsed", VM: "golden-slot1-abc", Error: why})
	other.report(2) // read after the lapse, on the same link
	eventually(t, "the other Mac's report", func() bool {
		c.srv.mu.Lock()
		l := c.srv.links[other.id]
		c.srv.mu.Unlock()
		if l == nil {
			return false
		}
		l.mu.Lock()
		defer l.mu.Unlock()
		return len(l.slots) == 2
	})
	if c.srv.state.handout("golden-slot1-abc") == nil {
		t.Fatal("another Mac's lapse forgot this one's hand-out")
	}

	wsjson.Write(ctx, host.conn, message{Type: "lapsed", VM: "golden-slot1-abc", Error: why})
	released := `"event":"released","host":"` + host.id + `","client":"` + client + `","vm":"golden-slot1-abc","reason":"` + why + `"`
	eventually(t, "the lapse to be audited", func() bool {
		audited, _ := os.ReadFile(filepath.Join(c.dir, "audit.log"))
		return strings.Contains(string(audited), released)
	})
	if c.srv.state.handout("golden-slot1-abc") != nil {
		t.Fatal("the lapsed VM is still handed out")
	}
	audited, _ := os.ReadFile(filepath.Join(c.dir, "audit.log"))
	if n := strings.Count(string(audited), `"event":"released"`); n != 1 {
		t.Fatalf("%d released events, so the other Mac's lapse counted:\n%s", n, audited)
	}
	exec := `{"op":"exec","vm":"golden-slot1-abc","command":"uname"}`
	if got := ask(t, conn, message{ID: "3", Op: "exec", Serve: exec}); got[0].Error != why {
		t.Fatalf("the holder's next request says %+v", got)
	}
	if got := ask(t, otherConn, message{ID: "4", Op: "exec", Serve: exec}); !strings.Contains(got[0].Error, "isn't a VM you acquired") {
		t.Fatalf("another client hears %+v", got)
	}
}

// readAnswers reads a client link until each of ids has its last answer, and returns those.
func readAnswers(t *testing.T, conn *websocket.Conn, ids ...string) map[string]message {
	t.Helper()
	ctx, cancel := contextWithTimeout()
	defer cancel()
	last := map[string]message{}
	for len(last) < len(ids) {
		var m message
		if err := wsjson.Read(ctx, conn, &m); err != nil {
			t.Fatalf("waiting for %v: %v; so far %+v", ids, err, last)
		}
		if m.Done && slices.Contains(ids, m.ID) {
			last[m.ID] = m
		}
	}
	return last
}

// A Mac serving several images takes acquires for each, with each slot counted for its own image
// and the image sent on; one image's acquire on its way doesn't hold up another's. An older Mac
// beside it, whose hello names one image and whose slots name none, takes that image's acquires.
func TestAMacOfSeveralImagesTakesAcquiresForEach(t *testing.T) {
	c := newTestControl(t)
	older := c.startFakeHost(t, "golden", 1)
	both := c.startFakeHostSaying(t, "mac-both", message{Type: "hello", Images: []string{"pa", "pb"}})
	both.reportSlots([]slot{{Number: 1, State: "warm", Image: "pa"}, {Number: 2, State: "warm", Image: "pb"}})
	c.waitFor(t, "both Macs online with their images", func(list []hostStatus) bool {
		seen := map[string]bool{}
		for _, h := range list {
			if h.Online && len(h.Slots) > 0 {
				seen[strings.Join(h.Images, ",")+":"+h.Slots[0].Image] = true
			}
		}
		return seen["golden:"] && seen["pa,pb:pa"]
	})
	_, conn := c.newClient(t)
	if got := ask(t, conn, message{ID: "1", Op: "acquire"}); !strings.Contains(got[0].Error, "golden, pa, pb") {
		t.Fatalf("no image with three in the pool: %+v", got)
	}

	hold := make(chan struct{})
	both.mu.Lock()
	both.hold = hold
	both.mu.Unlock()
	ctx, cancel := contextWithTimeout()
	defer cancel()
	wsjson.Write(ctx, conn, message{Type: "request", ID: "2", Op: "acquire", Image: "pa"})
	eventually(t, "the Mac to get pa's acquire", func() bool { return both.sawRequest("acquire") })
	wsjson.Write(ctx, conn, message{Type: "request", ID: "3", Op: "acquire", Image: "pb"})
	eventually(t, "the Mac to get pb's acquire while pa's is on its way", func() bool {
		return strings.Contains(strings.Join(both.all(), "\n"), `"image":"pb"`)
	})
	close(hold)
	got := readAnswers(t, conn, "2", "3")
	if !strings.Contains(got["2"].Line, `"vm":"pa-slot1-abc"`) || !strings.Contains(got["3"].Line, `"vm":"pb-slot1-abc2"`) {
		t.Fatalf("acquires answered %+v", got)
	}
	for _, vm := range []string{"pa-slot1-abc", "pb-slot1-abc2"} {
		if h := c.srv.state.handout(vm); h == nil || h.Host != both.id {
			t.Fatalf("hand-out of %s: %+v", vm, h)
		}
	}

	if got := ask(t, conn, message{ID: "4", Op: "acquire", Image: "golden"}); !strings.Contains(got[len(got)-1].Line, "golden-slot1-abc") {
		t.Fatalf("acquire --image golden: %+v", got)
	}
	if h := c.srv.state.handout("golden-slot1-abc"); h == nil || h.Host != older.id {
		t.Fatalf("hand-out %+v, want it on the older Mac", h)
	}
}

// A cold slot restores when an acquire asks, so the pool takes a warm VM first, even from a Mac
// with fewer free slots, then cold ones, and never a held slot, which has no room to restore.
func TestColdSlotsServeOnceNoWarmOneIsFree(t *testing.T) {
	c := newTestControl(t)
	ubuntu := message{Type: "hello", Image: "ubuntu", Images: []string{"ubuntu"}}
	warm := c.startFakeHostSaying(t, "mac-warm", ubuntu)
	warm.reportSlots([]slot{{Number: 1, State: "warm", Image: "ubuntu", VM: "ubuntu-slot1-abc"}})
	cold := c.startFakeHostSaying(t, "mac-cold", ubuntu)
	cold.mu.Lock()
	cold.tag = "def"
	cold.mu.Unlock()
	coldSlots := []slot{{Number: 1, State: "cold", Image: "ubuntu"}, {Number: 2, State: "cold", Image: "ubuntu"}, {Number: 3, State: "held", Image: "ubuntu"}}
	cold.reportSlots(coldSlots)
	c.waitFor(t, "both Macs reporting", func(list []hostStatus) bool {
		reporting := 0
		for _, h := range list {
			if h.Online && len(h.Slots) > 0 {
				reporting++
			}
		}
		return reporting == 2
	})
	_, conn := c.newClient(t)
	for i, want := range []struct{ vm, host string }{
		{"ubuntu-slot1-abc", warm.id}, {"ubuntu-slot1-def", cold.id}, {"ubuntu-slot1-def2", cold.id},
	} {
		got := ask(t, conn, message{ID: strconv.Itoa(i), Op: "acquire"})
		if !strings.Contains(got[len(got)-1].Line, `"vm":"`+want.vm+`"`) {
			t.Fatalf("acquire %d answered %+v, want %s", i, got, want.vm)
		}
		if h := c.srv.state.handout(want.vm); h == nil || h.Host != want.host {
			t.Fatalf("hand-out of %s: %+v", want.vm, h)
		}
	}

	ctx, cancel := contextWithTimeout()
	defer cancel()
	wsjson.Write(ctx, conn, message{Type: "request", ID: "held", Op: "acquire"})
	var note message
	if err := wsjson.Read(ctx, conn, &note); err != nil || !strings.Contains(note.Note, "no VM of 'ubuntu' is free") {
		t.Fatalf("with only a held slot left: %+v, %v", note, err)
	}
	coldSlots[0].State, coldSlots[1].State, coldSlots[2].State = "assigned", "assigned", "cold"
	cold.reportSlots(coldSlots)
	if got := readAnswers(t, conn, "held"); !strings.Contains(got["held"].Line, `"vm":"ubuntu-slot1-def3"`) {
		t.Fatalf("once the held slot went cold: %+v", got)
	}
}

// Acquires on their way count on a host's warm slots of their image first, then its cold ones.
func TestReservationsCountOnWarmSlotsOfTheirImageFirst(t *testing.T) {
	s := &server{reserved: map[reservation]int{{"h", "pa"}: 2}}
	l := &link{slots: []slot{
		{Number: 1, State: "warm", Image: "pa"}, {Number: 2, State: "cold", Image: "pa"},
		{Number: 3, State: "cold", Image: "pa"}, {Number: 4, State: "warm", Image: "pb"},
		{Number: 5, State: "held", Image: "pa"},
	}}
	if warm, cold := s.free("h", l, "pa"); warm != 0 || cold != 1 {
		t.Fatalf("pa: %d warm, %d cold free", warm, cold)
	}
	if warm, cold := s.free("h", l, "pb"); warm != 1 || cold != 0 {
		t.Fatalf("pb: %d warm, %d cold free", warm, cold)
	}
}

// A VM restored from a cold slot isn't in the host's last report, so its image's cold slot is
// marked handed out, not another image's or a warm one.
func TestAHandOutFromAColdSlotMarksItsImagesColdSlot(t *testing.T) {
	l := &link{slots: []slot{
		{Number: 1, State: "cold", Image: "pa"}, {Number: 2, State: "warm", Image: "pb", VM: "pb-2"},
		{Number: 3, State: "cold", Image: "pb"},
	}}
	l.markAssigned("pb-3", "pb")
	if l.slots[0].State != "cold" || l.slots[1].State != "warm" || l.slots[2].State != "assigned" {
		t.Fatalf("slots %+v", l.slots)
	}
}
