package main

import (
	"fmt"
	"os"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// outputGrace is how long run waits, once the command has exited, for the end of its output. A
// program the command left running, as with `start /b`, keeps the output open, so run answers
// without waiting for it.
const outputGrace = time.Second

// starting serializes process creation: a child inherits every inheritable handle, so a pipe's
// write end is inheritable only while its own process starts, and two starts at once would hand
// each other's pipes on and keep them open.
var starting sync.Mutex

// run runs `command` through cmd.exe, as the account signed in at the console, on its desktop, or
// as SYSTEM with root, and streams its output and error as lines. Output still open outputGrace
// after the command exits is read and dropped until it closes, so a program left running doesn't
// fail writing to a closed pipe.
func run(command string, root bool, out *answerer) response {
	system, err := windows.GetSystemDirectory()
	if err != nil {
		return failed("can't start the command: " + err.Error())
	}
	reader, process, err := startPiped(system+`\cmd.exe`, `cmd.exe /d /s /c "`+command+`"`, root)
	if err != nil {
		return failed("can't start the command: " + err.Error())
	}
	defer windows.CloseHandle(process)
	var mu sync.Mutex
	stopped := false
	send := func(rs ...response) {
		mu.Lock()
		defer mu.Unlock()
		if !stopped {
			out.send(rs...)
		}
	}
	done := make(chan struct{})
	go func() {
		streamLines(reader, send)
		reader.Close()
		close(done)
	}()
	status := int(int32(wait(process)))
	select {
	case <-done:
	case <-time.After(outputGrace):
		mu.Lock()
		stopped = true
		mu.Unlock()
	}
	return exited(status)
}

// startPiped starts the program at appPath with the command line commandLine, as start does,
// and returns a pipe that reads its output and error, and the process.
func startPiped(appPath, commandLine string, root bool) (*os.File, windows.Handle, error) {
	var r, w windows.Handle
	sa := windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{}))}
	if err := windows.CreatePipe(&r, &w, &sa, 0); err != nil {
		return nil, 0, err
	}
	process, err := start(appPath, commandLine, root, w)
	if err != nil {
		windows.CloseHandle(r)
		return nil, 0, err
	}
	return os.NewFile(uintptr(r), "output"), process, nil
}

// wait waits for `process` to end and gives its exit code.
func wait(process windows.Handle) uint32 {
	windows.WaitForSingleObject(process, windows.INFINITE)
	var code uint32
	windows.GetExitCodeProcess(process, &code)
	return code
}

// start starts the program at appPath with the command line commandLine, as the account signed
// in at the console, on its desktop, or as SYSTEM with root, with its output and error going to
// `w`, which it closes, and returns the process.
func start(appPath, commandLine string, root bool, w windows.Handle) (windows.Handle, error) {
	app, err := windows.UTF16PtrFromString(appPath)
	if err != nil {
		windows.CloseHandle(w)
		return 0, err
	}
	line, err := windows.UTF16PtrFromString(commandLine)
	if err != nil {
		windows.CloseHandle(w)
		return 0, fmt.Errorf("the command has a NUL character")
	}
	si := windows.StartupInfo{Cb: uint32(unsafe.Sizeof(windows.StartupInfo{})), Flags: windows.STARTF_USESTDHANDLES, StdOutput: w, StdErr: w}
	var pi windows.ProcessInformation

	starting.Lock()
	defer starting.Unlock()
	defer windows.CloseHandle(w)
	windows.SetHandleInformation(w, windows.HANDLE_FLAG_INHERIT, windows.HANDLE_FLAG_INHERIT)
	if root {
		err = windows.CreateProcess(app, line, nil, nil, true, windows.CREATE_NO_WINDOW, nil, nil, &si, &pi)
	} else {
		err = startAsConsoleUser(app, line, &si, &pi)
	}
	if err != nil {
		return 0, err
	}
	windows.CloseHandle(pi.Thread)
	return pi.Process, nil
}

// startAsConsoleUser starts the process as the account signed in at the console, with its
// environment and profile folder, on its interactive desktop, so what it opens shows there.
func startAsConsoleUser(app, line *uint16, si *windows.StartupInfo, pi *windows.ProcessInformation) error {
	token, err := consoleUserToken()
	if err != nil {
		return err
	}
	defer token.Close()
	var env *uint16
	if err := windows.CreateEnvironmentBlock(&env, token, false); err != nil {
		return fmt.Errorf("can't read the account's environment: %w", err)
	}
	defer windows.DestroyEnvironmentBlock(env)
	var dir *uint16
	if home, err := token.GetUserProfileDirectory(); err == nil {
		dir, _ = windows.UTF16PtrFromString(home)
	}
	si.Desktop, _ = windows.UTF16PtrFromString(`winsta0\default`)
	return windows.CreateProcessAsUser(token, app, line, nil, nil, true,
		windows.CREATE_NO_WINDOW|windows.CREATE_UNICODE_ENVIRONMENT, env, dir, si, pi)
}

// consoleUserToken is the token of the account signed in at the console, which commands and
// file transfers run as.
func consoleUserToken() (windows.Token, error) {
	var token windows.Token
	if err := windows.WTSQueryUserToken(windows.WTSGetActiveConsoleSessionId(), &token); err != nil {
		return 0, fmt.Errorf("no one is signed in at the console: %w", err)
	}
	// An administrator signs in with a filtered token and an elevated one linked to it, as UAC
	// does. Commands get the elevated one, as a Linux guest's workload account has sudo without a
	// password; a standard account has no linked token and keeps its own.
	if !token.IsElevated() {
		if linked, err := token.GetLinkedToken(); err == nil {
			token.Close()
			token = linked
		}
	}
	return token, nil
}

var procSetSystemTime = windows.NewLazySystemDLL("kernel32.dll").NewProc("SetSystemTime")

// setClock sets the system clock, which SYSTEM may do, to `t`.
func setClock(t time.Time) error {
	u := t.UTC()
	st := windows.Systemtime{Year: uint16(u.Year()), Month: uint16(u.Month()), DayOfWeek: uint16(u.Weekday()),
		Day: uint16(u.Day()), Hour: uint16(u.Hour()), Minute: uint16(u.Minute()), Second: uint16(u.Second()),
		Milliseconds: uint16(u.Nanosecond() / 1e6)}
	if r, _, e := procSetSystemTime.Call(uintptr(unsafe.Pointer(&st))); r == 0 {
		return e
	}
	return nil
}
