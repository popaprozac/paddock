package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"math"
	"sort"
	"strings"
	"time"
)

// relayedOperations is what a client may ask of a VM it acquired, through the pool: serve's VM
// operations, task's bundles carried as data both ways, and a view's input and frames.
var relayedOperations = map[string]bool{"release": true, "renew": true, "exec": true, "axtree": true, "input": true, "screenshot": true, "task": true, "put": true, "get": true, "view": true}

// serveIdle is how long serve lets a VM go unused when an acquire doesn't say
// (WarmPool.defaultLease); the pool forwards it when its own maximum is shorter.
const serveIdle = time.Hour

// defaultMaxIdle is the longest a pool lets a VM go unused, unless run's -max-idle says otherwise.
const defaultMaxIdle = 24 * time.Hour

// maxLapses is how many lapsed VMs the control plane keeps the reason for, for their holders.
const maxLapses = 200

// lapse is a VM its Mac wiped because nobody used it for its lease.
type lapse struct {
	vm, client, why string
}

// maxTransfer is the most one request may send to a host, such as a task's bundle, so one can't
// fill a Mac's disk.
const maxTransfer = 1 << 30

// waiter is an acquire waiting for a free slot of its image, first come, first served.
type waiter struct {
	image    string
	assigned chan string // the host it was given, once there is one
}

// reservation is a host's slots of one image that acquires on their way are counting on.
type reservation struct{ host, image string }

// images is every golden image the host serves; a Mac before several names only one. The caller
// holds l.mu.
func (l *link) images() []string {
	if len(l.hello.Images) > 0 {
		return l.hello.Images
	}
	if l.hello.Image != "" {
		return []string{l.hello.Image}
	}
	return nil
}

// imageOf is a slot's golden image; the caller holds l.mu.
func (l *link) imageOf(s slot) string {
	if s.Image != "" {
		return s.Image
	}
	return l.hello.Image
}

// free is how many warm and cold slots of image a host has that no acquire on its way is counting
// on; the caller holds s.mu. Acquires count on warm slots first, as serve hands those out first. A
// cold slot restores when an acquire asks; a held one has no room to, so it isn't free.
func (s *server) free(host string, l *link, image string) (warm, cold int) {
	l.mu.Lock()
	if l.busy {
		l.mu.Unlock()
		return 0, 0
	}
	for _, slot := range l.slots {
		if l.imageOf(slot) != image {
			continue
		}
		switch slot.State {
		case "warm":
			warm++
		case "cold":
			cold++
		}
	}
	l.mu.Unlock()
	reserved := s.reserved[reservation{host, image}]
	fromWarm := min(reserved, warm)
	return warm - fromWarm, max(cold-(reserved-fromWarm), 0)
}

// placeLocked picks the online host with the most free warm slots of image, or with none, the
// most free cold ones, if any has one; the caller holds s.mu.
func (s *server) placeLocked(image string) (string, bool) {
	best, bestWarm, bestCold := "", 0, 0
	for host, l := range s.links {
		warm, cold := s.free(host, l, image)
		if warm+cold == 0 {
			continue
		}
		if best == "" || warm > bestWarm || warm == bestWarm && (cold > bestCold || cold == bestCold && host < best) {
			best, bestWarm, bestCold = host, warm, cold
		}
	}
	return best, best != ""
}

// dispatchLocked gives warm slots to waiting acquires in the order they came; the caller holds
// s.mu. It runs whenever the pool changes: a slot report, a link opening or closing, an acquire
// finishing on its host.
func (s *server) dispatchLocked() {
	kept := s.waiters[:0]
	for _, w := range s.waiters {
		if host, ok := s.placeLocked(w.image); ok {
			s.reserved[reservation{host, w.image}]++
			w.assigned <- host
			continue
		}
		kept = append(kept, w)
	}
	s.waiters = kept
}

func (s *server) poolChanged() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.dispatchLocked()
}

// onlineImages is the images online hosts serve, sorted.
func (s *server) onlineImages() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	seen := map[string]bool{}
	for _, l := range s.links {
		l.mu.Lock()
		for _, image := range l.images() {
			seen[image] = true
		}
		l.mu.Unlock()
	}
	images := make([]string, 0, len(seen))
	for image := range seen {
		images = append(images, image)
	}
	sort.Strings(images)
	return images
}

// chooseImage is the image an acquire asked for, or the pool's only one; or why there's none.
func (s *server) chooseImage(asked string) (string, error) {
	images := s.onlineImages()
	if len(images) == 0 {
		return "", fmt.Errorf("no Mac in the pool is online")
	}
	if asked == "" {
		if len(images) > 1 {
			return "", fmt.Errorf("the pool serves %s: choose one with --image", strings.Join(images, ", "))
		}
		return images[0], nil
	}
	for _, image := range images {
		if image == asked {
			return asked, nil
		}
	}
	return "", fmt.Errorf("no online Mac in the pool serves '%s'; it serves %s", asked, strings.Join(images, ", "))
}

// waitForSlot returns a host with a slot of image reserved for this acquire, waiting its
// turn behind earlier ones, or ahead of them all when it's back after a busy host; note tells the
// client it's waiting.
func (s *server) waitForSlot(ctx context.Context, image string, front bool, note func(string)) (string, error) {
	w := &waiter{image: image, assigned: make(chan string, 1)}
	s.mu.Lock()
	ahead := 0
	if front {
		s.waiters = append([]*waiter{w}, s.waiters...)
	} else {
		ahead = len(s.waiters)
		s.waiters = append(s.waiters, w)
	}
	s.dispatchLocked()
	s.mu.Unlock()
	select {
	case host := <-w.assigned:
		return host, nil
	default:
	}
	note(fmt.Sprintf("no VM of '%s' is free; waiting, %d ahead", image, ahead))
	select {
	case host := <-w.assigned:
		return host, nil
	case <-ctx.Done():
		s.mu.Lock()
		for i, other := range s.waiters {
			if other == w {
				s.waiters = append(s.waiters[:i], s.waiters[i+1:]...)
				break
			}
		}
		s.mu.Unlock()
		// Given a slot just as it gave up: hand the reservation back.
		select {
		case host := <-w.assigned:
			s.unreserve(host, image)
		default:
		}
		return "", ctx.Err()
	}
}

func (s *server) unreserve(host, image string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	key := reservation{host, image}
	if s.reserved[key] > 1 {
		s.reserved[key]--
	} else {
		delete(s.reserved, key)
	}
	s.dispatchLocked()
}

// serveRequest is the part of a serve request line the control plane reads to route and check it.
type serveRequest map[string]any

func parseServe(line string) (serveRequest, error) {
	var request serveRequest
	if err := json.Unmarshal([]byte(line), &request); err != nil || request == nil {
		return nil, fmt.Errorf("that isn't one of serve's requests")
	}
	return request, nil
}

func (r serveRequest) str(key string) string {
	value, _ := r[key].(string)
	return value
}

func (r serveRequest) line() string {
	data, _ := marshal(r)
	return string(data)
}

// marshal is json.Marshal without HTML escaping, which made each '<', '>' or '&' six bytes, and
// seven once the line was quoted in a message: a command full of them outgrew the Mac's limit.
func marshal(v any) ([]byte, error) {
	var b bytes.Buffer
	encoder := json.NewEncoder(&b)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(b.Bytes(), []byte("\n")), nil
}

// sendFailed is why a request for vm didn't reach the VM's Mac.
func sendFailed(vm string, err error) error {
	if errors.Is(err, errTooBig) {
		return fmt.Errorf("the request is too big: %w", err)
	}
	return fmt.Errorf("the Mac running '%s' isn't reachable: %v", vm, err)
}

// relayAcquire places an acquire on a host with a free slot of the image, warm or cold, waiting
// its turn if none is, and records the VM as the client's.
func (s *server) relayAcquire(ctx context.Context, client string, l *clientLink, request message) {
	fail := func(err error) {
		_ = l.write(ctx, message{Type: "response", ID: request.ID, Error: err.Error(), Done: true})
	}
	forward := serveRequest{"op": "acquire"}
	asked := serveRequest{}
	if request.Serve != "" {
		var err error
		if asked, err = parseServe(request.Serve); err != nil {
			fail(err)
			return
		}
		if allow, ok := asked["allow"]; ok {
			forward["allow"] = allow
		}
	}
	idle, err := s.idleFor(asked["idle"])
	if err != nil {
		fail(err)
		return
	}
	forward["idle"] = idle
	image, err := s.chooseImage(request.Image)
	if err != nil {
		fail(err)
		return
	}
	forward["image"] = image // a Mac before several images ignores it
	note := func(note string) {
		_ = l.write(ctx, message{Type: "response", ID: request.ID, Note: note})
	}
	var host string
	var got serveRequest
	for busy := false; ; {
		if host, err = s.waitForSlot(ctx, image, busy, note); err != nil {
			return // the client went away
		}
		if got, busy, err = s.acquireOn(ctx, host, image, forward); err != nil {
			fail(err)
			return
		}
		if !busy {
			break
		}
	}
	vm := got.str("vm")
	if err := s.state.addHandout(handout{VM: vm, Host: host, Client: client, Image: image, Since: s.now()}); errors.Is(err, errHandedOut) {
		s.audit.record(auditEvent{Event: "acquire-refused", Client: client, Host: host, VM: vm, Reason: "the Mac handed out a VM that " + err.Error()})
		fail(fmt.Errorf("the Mac handed out '%s', which %v", vm, err))
		return
	} else if err != nil {
		log.Printf("can't save a hand-out: %v", err)
	}
	s.audit.record(auditEvent{Event: "handed-out", Client: client, Host: host, VM: vm, Image: image})
	if member := s.state.member(hostKind, host); member != nil {
		got["host"] = member.Name
	}
	// A client that left while its acquire was on its way would never know to release the VM.
	if ctx.Err() != nil || l.write(ctx, message{Type: "response", ID: request.ID, Line: got.line(), Done: true}) != nil {
		s.releaseOn(client, host, vm, "the client left before its VM reached it")
	}
}

// acquireOn asks host's serve for a VM of image, with a slot reserved for it. Busy means the host
// had none free after all: its last report is up to a second old, a person at that Mac may have
// taken the slot, or a cold slot may have lost its room. The host is then offered no acquire until
// it reports again.
func (s *server) acquireOn(ctx context.Context, host, image string, forward serveRequest) (serveRequest, bool, error) {
	defer s.unreserve(host, image)
	answers, cancel, err := s.forward(ctx, host, forward.line())
	if err != nil {
		return nil, false, err
	}
	defer cancel()
	for answer := range answers {
		if answer.Error != "" {
			return nil, false, fmt.Errorf("%s", answer.Error)
		}
		got, err := parseServe(answer.Line)
		if err != nil {
			return nil, false, err
		}
		if got["busy"] == true {
			s.markHost(host, func(l *link) { l.busy = true })
			return nil, true, nil
		}
		if problem := got.str("error"); problem != "" {
			return nil, false, fmt.Errorf("%s", problem)
		}
		if vm := got.str("vm"); vm != "" {
			// Until the host's next report says so, the slot it handed out isn't free.
			s.markHost(host, func(l *link) { l.markAssigned(vm, image) })
			return got, false, nil
		}
	}
	return nil, false, fmt.Errorf("%s didn't hand out a VM", host)
}

// markHost changes what the control plane knows of an online host until the host reports again.
func (s *server) markHost(host string, change func(*link)) {
	s.mu.Lock()
	l := s.links[host]
	s.mu.Unlock()
	if l == nil {
		return
	}
	l.mu.Lock()
	change(l)
	l.mu.Unlock()
}

// markAssigned marks the slot that held vm as handed out, or failing that the first cold slot of
// image, as one restored for the acquire reports no VM, then its first warm one; the caller holds
// l.mu. A report sent after the hand-out names vm's slot assigned already, and another slot is
// still free.
func (l *link) markAssigned(vm, image string) {
	cold, warm := -1, -1
	for i, slot := range l.slots {
		if slot.VM == vm {
			if slot.State == "warm" {
				l.slots[i].State = "assigned"
			}
			return
		}
		if l.imageOf(slot) != image {
			continue
		}
		if cold < 0 && slot.State == "cold" {
			cold = i
		}
		if warm < 0 && slot.State == "warm" {
			warm = i
		}
	}
	if cold < 0 {
		cold = warm
	}
	if cold >= 0 {
		l.slots[cold].State = "assigned"
	}
}

// relayVM passes a client's request for a VM it acquired to the VM's host, and the host's answers
// back. Anything that names a file on the host is dropped, and the host refuses it as well.
func (s *server) relayVM(ctx context.Context, client string, l *clientLink, request message) {
	fail := func(err error) {
		_ = l.write(ctx, message{Type: "response", ID: request.ID, Error: err.Error(), Done: true})
	}
	asked, h, err := s.ownedRequest(client, request)
	if err != nil {
		fail(err)
		return
	}
	op, vm := asked.str("op"), asked.str("vm")
	s.audit.record(auditEvent{Event: "request", Client: client, Host: h.Host, VM: vm, Op: op})
	answers, cancel, err := s.forward(ctx, h.Host, asked.line())
	if err != nil {
		fail(sendFailed(vm, err))
		return
	}
	defer cancel()
	released := false
	pass(ctx, l, request.ID, answers, func(answer message) {
		if op == "release" && answer.Line != "" {
			if got, err := parseServe(answer.Line); err == nil && got.str("error") == "" {
				released = true
			}
		}
	})
	if released {
		removed, err := s.state.removeHandout(vm)
		if err != nil {
			log.Printf("can't save a release: %v", err)
		}
		if removed {
			s.audit.record(auditEvent{Event: "released", Client: client, Host: h.Host, VM: vm})
		}
	}
}

// pass sends a host's answers on to the client, each seen by look first, until they end or the
// client goes away.
func pass(ctx context.Context, l *clientLink, id string, answers <-chan message, look func(message)) {
	for answer := range answers {
		look(answer)
		reply := message{Type: "response", ID: id, Line: answer.Line, Data: answer.Data, Error: answer.Error, Done: answer.Done}
		if err := l.write(ctx, reply); err != nil {
			return
		}
	}
}

// ownedRequest reads a client's request for a VM, checks it's the operation the request is routed
// as and the VM is the client's, and drops any path naming a file on the host; it returns the
// request and the VM's hand-out.
func (s *server) ownedRequest(client string, request message) (serveRequest, *handout, error) {
	asked, err := parseServe(request.Serve)
	if err != nil {
		return nil, nil, err
	}
	op, vm := asked.str("op"), asked.str("vm")
	if !relayedOperations[op] {
		return nil, nil, fmt.Errorf("the pool doesn't relay '%s'", op)
	}
	if op != request.Op {
		return nil, nil, fmt.Errorf("the request is for '%s' but carries '%s'", request.Op, op)
	}
	h := s.state.handout(vm)
	if h == nil || h.Client != client {
		if why := s.lapsed(client, vm); why != "" {
			return nil, nil, errors.New(why)
		}
		return nil, nil, fmt.Errorf("'%s' isn't a VM you acquired from this pool", vm)
	}
	delete(asked, "bundle")
	delete(asked, "result")
	delete(asked, "file")
	return asked, h, nil
}

// relayTask runs a task, or a put, in a VM the client acquired: the client's bundle or file goes to
// the VM's host in pieces as they come, and the host's answers, with any bundle of new commits as
// data, come back.
func (s *server) relayTask(ctx context.Context, client string, l *clientLink, request message, uploads *upload) {
	defer l.dropUpload(request.ID, uploads)
	fail := func(err error) {
		_ = l.write(ctx, message{Type: "response", ID: request.ID, Error: err.Error(), Done: true})
	}
	asked, h, err := s.ownedRequest(client, request)
	if err != nil {
		fail(err)
		return
	}
	s.audit.record(auditEvent{Event: "request", Client: client, Host: h.Host, VM: h.VM, Op: request.Op})
	f, err := s.send(ctx, h.Host, asked.line())
	if err != nil {
		fail(sendFailed(h.VM, err))
		return
	}
	defer f.cancel()
	uploaded := make(chan error, 1)
	go func() {
		total := 0
		for {
			select {
			case piece, open := <-uploads.pieces:
				if !open { // closed after the last piece
					uploaded <- nil
					return
				}
				total += len(piece.Data)
				if total > maxTransfer {
					uploaded <- fmt.Errorf("the upload is over %d GB, the most the pool carries", maxTransfer>>30)
					return
				}
				if err := f.upload(ctx, piece.Data, piece.Done); err != nil {
					uploaded <- err
					return
				}
			case <-ctx.Done(): // the client left mid-upload: nothing closes uploads then
				uploaded <- ctx.Err()
				return
			}
		}
	}()
	if err := <-uploaded; err != nil {
		// The Mac holds part of the bundle: have it drop that, not wait for the rest.
		_ = f.link.write(message{Type: "cancel", ID: f.id})
		fail(err)
		return
	}
	pass(ctx, l, request.ID, f.answers, func(message) {})
}

// relayStream runs a request whose client keeps sending while the host answers, such as a view of
// a VM: the client's uploads go to the host as they come, the host's answers come back as they
// come, and a client that leaves has the request cancelled on the Mac, which stops it.
func (s *server) relayStream(ctx context.Context, client string, l *clientLink, request message, uploads *upload) {
	defer l.dropUpload(request.ID, uploads)
	fail := func(err error) {
		_ = l.write(ctx, message{Type: "response", ID: request.ID, Error: err.Error(), Done: true})
	}
	asked, h, err := s.ownedRequest(client, request)
	if err != nil {
		fail(err)
		return
	}
	s.audit.record(auditEvent{Event: "request", Client: client, Host: h.Host, VM: h.VM, Op: request.Op})
	f, err := s.send(ctx, h.Host, asked.line())
	if err != nil {
		fail(sendFailed(h.VM, err))
		return
	}
	defer f.cancel()
	finished := make(chan struct{})
	defer close(finished)
	go func() {
		for {
			select {
			case piece, open := <-uploads.pieces:
				if !open { // closed after the client's last piece
					return
				}
				if err := f.upload(ctx, piece.Data, piece.Done); err != nil {
					return
				}
			case <-finished:
				return
			}
		}
	}()
	// Not pass: a quiet view sends nothing for a while, so this also watches for the client leaving.
	for {
		select {
		case answer, open := <-f.answers:
			if !open {
				return
			}
			reply := message{Type: "response", ID: request.ID, Line: answer.Line, Data: answer.Data, Error: answer.Error, Done: answer.Done}
			if err := l.write(ctx, reply); err == nil {
				continue
			}
		case <-ctx.Done():
		}
		// The client left with the request still running: tell the Mac to stop it.
		_ = f.link.write(message{Type: "cancel", ID: f.id})
		return
	}
}

// releaseAll hands back every VM a client holds, as when it's removed or logs out, so a removed
// person keeps nothing.
func (s *server) releaseAll(client string) {
	for _, h := range s.state.handoutsWhere(func(h handout) bool { return h.Client == client }) {
		s.releaseOn(client, h.Host, h.VM, "client removed")
	}
}

// forgetMissing forgets host's hand-outs whose VM its report names in no slot: its serve stopped
// or restarted, which deletes them. A VM still in a slot stays, even warm, as in a report sent
// just before the hand-out; serve names every clone anew, so a restart leaves no old name. Of the
// VMs it still has, the releases it didn't answer are sent again.
func (s *server) forgetMissing(host string, slots []slot) {
	reported := map[string]bool{}
	for _, slot := range slots {
		reported[slot.VM] = true
	}
	for _, h := range s.state.handoutsWhere(func(h handout) bool { return h.Host == host && !reported[h.VM] }) {
		removed, err := s.state.removeHandout(h.VM)
		if err != nil {
			log.Printf("can't save a release: %v", err)
		}
		if removed {
			s.audit.record(auditEvent{Event: "released", Client: h.Client, Host: host, VM: h.VM, Reason: "the Mac no longer has it"})
		}
	}
	for _, h := range s.state.handoutsWhere(func(h handout) bool { return h.Host == host && reported[h.VM] && h.Releasing != "" }) {
		go s.releaseOn(h.Client, host, h.VM, h.Releasing) // its answer comes through the read loop that called this
	}
}

// forgetLapsed forgets the hand-out of a VM its host wiped because nobody used it for its lease,
// and keeps why, so its holder's next request says so rather than that the VM isn't theirs.
func (s *server) forgetLapsed(host, vm, why string) {
	h := s.state.handout(vm)
	if h == nil || h.Host != host || why == "" {
		return
	}
	removed, err := s.state.removeHandout(vm)
	if err != nil {
		log.Printf("can't save a release: %v", err)
	}
	if !removed {
		return
	}
	s.audit.record(auditEvent{Event: "released", Client: h.Client, Host: host, VM: vm, Reason: why})
	s.mu.Lock()
	defer s.mu.Unlock()
	s.lapses = append(s.lapses, lapse{vm: vm, client: h.Client, why: why})
	if len(s.lapses) > maxLapses {
		s.lapses = s.lapses[1:]
	}
}

// lapsed is why the VM the client held lapsed, or "" if it didn't.
func (s *server) lapsed(client, vm string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := len(s.lapses) - 1; i >= 0; i-- {
		if l := s.lapses[i]; l.vm == vm && l.client == client {
			return l.why
		}
	}
	return ""
}

// idleFor is the idle time to forward with an acquire that asked for these seconds, or for none:
// serve's own default, but never more than this pool allows.
func (s *server) idleFor(asked any) (int64, error) {
	if asked == nil {
		return int64(min(serveIdle, s.maxIdle) / time.Second), nil
	}
	seconds, ok := asked.(float64)
	if !ok || seconds < 1 || seconds != math.Trunc(seconds) {
		return 0, errors.New("idle is a whole number of seconds")
	}
	if seconds > s.maxIdle.Seconds() {
		return 0, fmt.Errorf("this pool lets a VM go unused for at most %s", shortDuration(s.maxIdle))
	}
	return int64(seconds), nil
}

// shortDuration is d as "24h", "1h30m" or "45s", without Go's trailing zero units.
func shortDuration(d time.Duration) string {
	text := d.String()
	if strings.HasSuffix(text, "m0s") {
		text = strings.TrimSuffix(text, "0s")
	}
	if strings.HasSuffix(text, "h0m") {
		text = strings.TrimSuffix(text, "0m")
	}
	return text
}

// releaseOn hands a VM back to its host and, once the host answers, forgets its hand-out,
// recording why. Until then the hand-out is kept as being released, and forgetMissing tries again.
func (s *server) releaseOn(client, host, vm, reason string) {
	if err := s.state.markReleasing(vm, reason); err != nil {
		log.Printf("can't save a release: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	answered := false
	if answers, stop, err := s.forward(ctx, host, serveRequest{"op": "release", "vm": vm}.line()); err == nil {
		for answer := range answers {
			answered = answered || answer.Line != ""
		}
		stop()
	}
	if !answered {
		log.Printf("%s didn't answer the release of %s: sending it again when it reports", host, vm)
		return
	}
	if removed, _ := s.state.removeHandout(vm); removed {
		s.audit.record(auditEvent{Event: "released", Client: client, Host: host, VM: vm, Reason: reason})
	}
}
