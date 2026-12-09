package main

import (
	"context"
	"log"
	"net/http"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

// clientLink is a client's open connection: a person's CLI or an agent. A client can hold several
// at once, such as a command and an MCP session.
type clientLink struct {
	conn      *websocket.Conn
	remote    string
	connected time.Time
	mu        sync.Mutex
	lastSeen  time.Time
	uploads   map[string]*upload // data the client sends after a request, by the request's ID
}

// upload is the data a client sends after one request, in pieces.
type upload struct {
	pieces chan message
	gone   chan struct{} // closed once the request stops reading pieces
}

// clientLink takes a client's WebSocket, has it prove it holds its enrolled key, then answers its
// requests, each with the request's ID, until the link closes.
func (s *server) clientLink(w http.ResponseWriter, r *http.Request) {
	address := addressOf(r)
	if !s.startPending(address) {
		http.Error(w, "too many links from this address waiting to authenticate", http.StatusServiceUnavailable)
		return
	}
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		s.endPending(address)
		return
	}
	client, err := s.authenticate(r.Context(), conn, clientKind)
	s.endPending(address)
	if err != nil {
		s.recordRefusal(auditEvent{Event: "client-link-refused", Client: client, Remote: r.RemoteAddr, Reason: err.Error()})
		conn.Close(websocket.StatusPolicyViolation, "not an enrolled client")
		return
	}
	l := &clientLink{conn: conn, remote: r.RemoteAddr, connected: s.now(), lastSeen: s.now()}
	s.registerClient(client, l)
	defer s.unregisterClient(client, l)
	// After registering: a removal before then found no link to close.
	member := s.state.member(clientKind, client)
	if member == nil {
		conn.Close(websocket.StatusPolicyViolation, "this client was removed from the control plane")
		return
	}
	s.markSeen(clientKind, client)
	s.audit.record(auditEvent{Event: "client-link-opened", Client: client, Name: member.Name, Remote: r.RemoteAddr})
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	if err := l.write(ctx, message{Type: "welcome", Client: client}); err != nil {
		return
	}
	go s.keepAlive(ctx, conn)
	for {
		var m message
		if err := wsjson.Read(ctx, conn, &m); err != nil {
			s.audit.record(auditEvent{Event: "client-link-closed", Client: client, Remote: l.remote, Reason: closeReason(err)})
			return
		}
		l.mu.Lock()
		l.lastSeen = s.now()
		l.mu.Unlock()
		if m.Type == "upload" && m.ID != "" {
			l.passUpload(m)
			continue
		}
		if m.Type != "request" || m.ID == "" {
			continue
		}
		s.answer(ctx, client, l, m)
	}
}

// answer runs one client request and sends its answers, the last marked done.
func (s *server) answer(ctx context.Context, client string, l *clientLink, request message) {
	reply := message{Type: "response", ID: request.ID, Done: true}
	switch request.Op {
	case "hosts":
		reply.Hosts = s.status(client)
		s.mu.Lock()
		waiting := len(s.waiters)
		s.mu.Unlock()
		reply.Waiting = &waiting
	case "acquire":
		go s.relayAcquire(ctx, client, l, request)
		return
	case "task", "put":
		// Expected before the next message is read, which may already be the upload's first piece.
		uploads := l.expectUpload(request.ID)
		go s.relayTask(ctx, client, l, request, uploads)
		return
	case "view":
		// The client's input comes as uploads while the frames go back, for as long as it lasts.
		uploads := l.expectUpload(request.ID)
		go s.relayStream(ctx, client, l, request, uploads)
		return
	case "logout":
		// The client removes itself: its VMs go back, its key is forgotten, and this and its other
		// links close.
		s.releaseAll(client)
		if member, err := s.state.remove(clientKind, client); err == nil {
			s.audit.record(auditEvent{Event: "client-removed", Client: client, Name: member.Name, Reason: "logged out"})
			log.Printf("client %s (%s) logged out", member.Name, client)
		}
		_ = l.write(ctx, reply)
		s.disconnectClient(client, websocket.StatusNormalClosure, "logged out")
		return
	default:
		if relayedOperations[request.Op] {
			go s.relayVM(ctx, client, l, request)
			return
		}
		reply.Error = "unknown request " + request.Op
	}
	_ = l.write(ctx, reply)
}

// expectUpload makes room for the data the client sends after request id.
func (l *clientLink) expectUpload(id string) *upload {
	u := &upload{pieces: make(chan message, 16), gone: make(chan struct{})}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.uploads == nil {
		l.uploads = map[string]*upload{}
	}
	l.uploads[id] = u
	return u
}

// passUpload hands a piece of a client's data to the request it's for; data nobody expects, or
// no longer does, is dropped. It never waits on a request that stopped reading, as one whose
// upload failed: this link's reads would stop with it.
func (l *clientLink) passUpload(m message) {
	l.mu.Lock()
	u := l.uploads[m.ID]
	if u != nil && m.Done {
		delete(l.uploads, m.ID)
	}
	l.mu.Unlock()
	if u == nil {
		return
	}
	select {
	case u.pieces <- m:
		if m.Done {
			close(u.pieces)
		}
	case <-u.gone:
	}
}

// dropUpload stops expecting data for request id; its request reads no more of u's pieces.
func (l *clientLink) dropUpload(id string, u *upload) {
	close(u.gone)
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.uploads[id] == u {
		delete(l.uploads, id)
	}
}

// write sends m. Answers to several requests on one link can be sent at once: the WebSocket
// library sends one whole message at a time.
func (l *clientLink) write(ctx context.Context, m message) error {
	return wsjson.Write(ctx, l.conn, m)
}

func (s *server) registerClient(client string, l *clientLink) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.clientLinks[client] == nil {
		s.clientLinks[client] = map[*clientLink]bool{}
	}
	s.clientLinks[client][l] = true
}

func (s *server) unregisterClient(client string, l *clientLink) {
	s.markSeen(clientKind, client)
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.clientLinks[client], l)
	if len(s.clientLinks[client]) == 0 {
		delete(s.clientLinks, client)
	}
}

// disconnectClient closes every link the client has open, as when it is removed.
func (s *server) disconnectClient(client string, code websocket.StatusCode, reason string) {
	s.mu.Lock()
	var links []*clientLink
	for l := range s.clientLinks[client] {
		links = append(links, l)
	}
	s.mu.Unlock()
	for _, l := range links {
		go l.conn.Close(code, reason)
	}
}

// clientStatus is a client as `paddock-control clients` shows it.
type clientStatus struct {
	ID       string    `json:"id"`
	Name     string    `json:"name"`
	Enrolled time.Time `json:"enrolled"`
	Links    int       `json:"links"`
	LastSeen time.Time `json:"lastSeen,omitzero"`
	Stale    bool      `json:"stale,omitempty"` // no links, and never linked or not for staleDays
}

func (s *server) clientStatus() []clientStatus {
	var list []clientStatus
	for _, member := range s.state.list(clientKind) {
		status := clientStatus{ID: member.ID, Name: member.Name, Enrolled: member.Enrolled, LastSeen: member.LastSeen}
		s.mu.Lock()
		for l := range s.clientLinks[member.ID] {
			status.Links++
			l.mu.Lock()
			if l.lastSeen.After(status.LastSeen) {
				status.LastSeen = l.lastSeen
			}
			l.mu.Unlock()
		}
		s.mu.Unlock()
		status.Stale = status.Links == 0 && stale(status.LastSeen, s.now())
		list = append(list, status)
	}
	return list
}
