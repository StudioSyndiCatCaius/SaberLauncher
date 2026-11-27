// Every Windows-specific proc: hidden child processes, console attach, file dialog, shell open.
package saber_recomp

import "core:strings"
import win "core:sys/windows"

// Runs a command line without a console window, stdout + stderr appended to log_path.
// Returns the exit code (-1 = could not start).
run_hidden :: proc(cmdline: string, log_path: string, workdir := "") -> int {
	sa := win.SECURITY_ATTRIBUTES{nLength = size_of(win.SECURITY_ATTRIBUTES), bInheritHandle = true}
	logw := win.utf8_to_wstring(log_path, context.temp_allocator)
	h := win.CreateFileW(logw, win.FILE_APPEND_DATA, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE, &sa, win.OPEN_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil)
	if h == win.INVALID_HANDLE_VALUE do return -1
	defer win.CloseHandle(h)

	si := win.STARTUPINFOW{cb = size_of(win.STARTUPINFOW), dwFlags = win.STARTF_USESTDHANDLES, hStdOutput = h, hStdError = h}
	pi: win.PROCESS_INFORMATION
	cmd := win.utf8_to_wstring(cmdline, context.temp_allocator)
	wd := win.utf8_to_wstring(workdir, context.temp_allocator) if workdir != "" else nil
	if !win.CreateProcessW(nil, cmd, nil, nil, true, win.CREATE_NO_WINDOW, nil, wd, &si, &pi) do return -1
	defer {win.CloseHandle(pi.hProcess); win.CloseHandle(pi.hThread)}
	win.WaitForSingleObject(pi.hProcess, win.INFINITE)
	code: win.DWORD
	win.GetExitCodeProcess(pi.hProcess, &code)
	return int(code)
}

// Starts a command line without a console window (stdout + stderr appended to log_path) and returns at once;
// poll it with process_wait. ok = false: could not start.
Process :: struct {handle, thread: win.HANDLE}

start_hidden :: proc(cmdline: string, log_path: string, workdir := "") -> (p: Process, ok: bool) {
	sa := win.SECURITY_ATTRIBUTES{nLength = size_of(win.SECURITY_ATTRIBUTES), bInheritHandle = true}
	logw := win.utf8_to_wstring(log_path, context.temp_allocator)
	h := win.CreateFileW(logw, win.FILE_APPEND_DATA, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE, &sa, win.OPEN_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil)
	if h == win.INVALID_HANDLE_VALUE do return {}, false
	defer win.CloseHandle(h)
	si := win.STARTUPINFOW{cb = size_of(win.STARTUPINFOW), dwFlags = win.STARTF_USESTDHANDLES, hStdOutput = h, hStdError = h}
	pi: win.PROCESS_INFORMATION
	cmd := win.utf8_to_wstring(cmdline, context.temp_allocator)
	wd := win.utf8_to_wstring(workdir, context.temp_allocator) if workdir != "" else nil
	if !win.CreateProcessW(nil, cmd, nil, nil, true, win.CREATE_NO_WINDOW, nil, wd, &si, &pi) do return {}, false
	return Process{pi.hProcess, pi.hThread}, true
}

// Waits up to ms; done = the process ended (its handles are closed then), code = its exit code.
process_wait :: proc(p: ^Process, ms: u32) -> (done: bool, code: int) {
	if win.WaitForSingleObject(p.handle, win.DWORD(ms)) != win.WAIT_OBJECT_0 do return false, 0
	c: win.DWORD
	win.GetExitCodeProcess(p.handle, &c)
	win.CloseHandle(p.handle); win.CloseHandle(p.thread)
	p^ = {}
	return true, int(c)
}

// The exe is a GUI-subsystem app; when started from a terminal, print there.
attach_parent_console :: proc() -> bool {
	ATTACH_PARENT_PROCESS :: ~win.DWORD(0)
	return bool(win.AttachConsole(ATTACH_PARENT_PROCESS))
}

open_file_dialog :: proc(title: string, filter: string) -> (string, bool) {
	buf: [1024]u16
	// filter: "CHIP-8 ROMs|*.ch8;*.c8|All files|*.*" -> NUL separated, double NUL ended
	f := strings.concatenate({strings.join(strings.split(filter, "|", context.temp_allocator), "\x00", context.temp_allocator), "\x00\x00"}, context.temp_allocator)
	ofn := win.OPENFILENAMEW {
		lStructSize = size_of(win.OPENFILENAMEW),
		lpstrFilter = win.utf8_to_wstring(f, context.temp_allocator),
		lpstrFile   = cstring16(&buf[0]),
		nMaxFile    = len(buf),
		lpstrTitle  = win.utf8_to_wstring(title, context.temp_allocator),
		Flags       = win.OFN_PATHMUSTEXIST | win.OFN_FILEMUSTEXIST | win.OFN_NOCHANGEDIR,
	}
	if !win.GetOpenFileNameW(&ofn) do return "", false
	s, _ := win.wstring_to_utf8(cstring16(&buf[0]), -1, context.allocator)
	return s, true
}

shell_open :: proc(path: string) {
	win.ShellExecuteW(nil, win.L("open"), win.utf8_to_wstring(path, context.temp_allocator), nil, nil, win.SW_SHOWNORMAL)
}

// Modern folder picker (IFileOpenDialog + FOS_PICKFOLDERS).
pick_folder_dialog :: proc(title: string) -> (string, bool) {
	win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer win.CoUninitialize()
	dlg: ^win.IFileOpenDialog
	if win.CoCreateInstance(win.CLSID_FileOpenDialog, nil, win.CLSCTX_INPROC_SERVER, win.IID_IFileOpenDialog, cast(^win.LPVOID)&dlg) < 0 do return "", false
	defer dlg->Release()
	fos: win.FILEOPENDIALOGOPTIONS
	dlg->GetOptions(&fos)
	dlg->SetOptions(fos | win.FOS_PICKFOLDERS | win.FOS_FORCEFILESYSTEM | win.FOS_PATHMUSTEXIST)
	dlg->SetTitle(win.utf8_to_wstring(title, context.temp_allocator))
	if dlg->Show(nil) < 0 do return "", false
	item: ^win.IShellItem
	if dlg->GetResult(&item) < 0 do return "", false
	defer item->Release()
	name: win.LPWSTR
	if item->GetDisplayName(.FILESYSPATH, &name) < 0 do return "", false
	defer win.CoTaskMemFree(name)
	s, _ := win.wstring_to_utf8(cstring16(name), -1, context.allocator)
	return s, true
}
